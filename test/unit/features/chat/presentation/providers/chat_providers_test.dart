// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_ru.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/test_data_builders.dart';

void main() {
  setUpAll(() {
    registerFallbackValue(MessagePageCursor.fromMessage(buildTestMessage()));
  });

  group('paginated lifecycle', () {
    for (final atCount in [false, true]) {
      test(
        'initial ${atCount ? 'count' : 'page'} failure can refresh',
        () async {
          final h = _PagingHarness();
          if (atCount) {
            h.repo.pages.single.complete([buildTestMessage()]);
            await h.container.pump();
            h.repo.counts.single.completeError(StateError('count'));
          } else {
            h.repo.pages.single.completeError(StateError('page'));
          }
          await h.container.pump();
          expect(h.state.isLoadingInitial, isFalse);
          expect(h.state.error?.error, isA<StateError>());
          await h.notifier.loadMoreMessages();
          expect(h.repo.pages, hasLength(1));
          final refresh = h.notifier.refresh();
          expect(h.state.error, isNull);
          expect(h.state.isLoadingInitial, isTrue);
          h.repo.pages.last.complete([buildTestMessage(id: 7)]);
          await h.container.pump();
          h.repo.counts.last.complete(1);
          await refresh;
          expect(h.state.messages.single.id, 7);
          expect(h.state.error, isNull);
          expect(h.state.isLoadingInitial, isFalse);
        },
      );
    }

    for (final phase in ['page', 'count', 'more']) {
      for (final fail in [false, true]) {
        test('dispose during $phase, late failure=$fail', () async {
          final repo = _ControlledRepository();
          final container = ProviderContainer(
            overrides: [
              messageRepositoryProvider.overrideWithValue(repo),
              messageWindowWatchProvider.overrideWithValue(
                (_, _) => const Stream<List<Message>>.empty(),
              ),
            ],
          );
          container.listen(paginatedMessagesProvider(1), (_, _) {});
          Future<void>? more;
          if (phase != 'page') {
            repo.pages.single.complete([buildTestMessage()]);
            await container.pump();
          }
          if (phase == 'more') {
            repo.counts.single.complete(100);
            await container.pump();
            more = container
                .read(paginatedMessagesProvider(1).notifier)
                .loadMoreMessages();
          }
          container.dispose();
          if (phase == 'count') {
            if (fail) {
              repo.counts.single.completeError(StateError('disposed count'));
            } else {
              repo.counts.single.complete(100);
            }
          } else {
            if (fail) {
              repo.pages.last.completeError(StateError('disposed page'));
            } else {
              repo.pages.last.complete([buildTestMessage()]);
            }
          }
          await more;
          // Drain async continuations without a timer or a disposed container.
          await Future<void>.value();
          await Future<void>.value();
          expect(repo.pages.length, phase == 'more' ? 2 : 1);
          expect(repo.counts.length, phase == 'page' ? 0 : 1);
        });
      }
    }

    test(
      'last listener leaving releases state and re-listening reloads',
      () async {
        final h = _PagingHarness();
        await h.initial();
        final oldNotifier = h.notifier;
        h.subscription.close();
        await h.container.pump();
        expect(h.container.exists(paginatedMessagesProvider(1)), isFalse);
        final sub = h.container.listen(paginatedMessagesProvider(1), (_, _) {});
        addTearDown(sub.close);
        expect(identical(oldNotifier, h.notifier), isFalse);
        expect(h.state.messages, isEmpty);
        h.repo.pages.last.complete([buildTestMessage(id: 9)]);
        await h.container.pump();
        h.repo.counts.last.complete(1);
        await h.container.pump();
        expect(h.state.messages.single.id, 9);
      },
    );

    for (final newOutcome in ['pending', 'success', 'error']) {
      test('stale page failure leaves new $newOutcome untouched', () async {
        final h = _PagingHarness();
        await h.initial();
        final more = h.notifier.loadMoreMessages();
        final stale = h.repo.pages.last;
        final refresh = h.notifier.refresh();
        if (newOutcome == 'success') {
          h.repo.pages.last.complete([buildTestMessage(id: 9)]);
          await h.container.pump();
          h.repo.counts.last.complete(1);
          await refresh;
        } else if (newOutcome == 'error') {
          h.repo.pages.last.completeError(ArgumentError('new'));
          await refresh;
        }
        final before = h.state;
        stale.completeError(StateError('old'));
        await more;
        expect(identical(h.state, before), isTrue);
        if (newOutcome == 'pending') {
          expect(h.state.isLoadingInitial, isTrue);
          h.repo.pages.last.complete([]);
          await h.container.pump();
          h.repo.counts.last.complete(0);
          await refresh;
        }
      });
    }

    for (final fail in [false, true]) {
      test('refresh rejects stale initial count failure=$fail', () async {
        final h = _PagingHarness();
        h.repo.pages.single.complete([buildTestMessage(id: 1)]);
        await h.container.pump();
        final oldCount = h.repo.counts.single;
        final refresh = h.notifier.refresh();
        h.repo.pages.last.complete([buildTestMessage(id: 2)]);
        await h.container.pump();
        h.repo.counts.last.complete(1);
        await refresh;
        final before = h.state;
        if (fail) {
          oldCount.completeError(StateError('old count'));
        } else {
          oldCount.complete(200);
        }
        await h.container.pump();
        expect(identical(h.state, before), isTrue);
      });
    }

    test('stale initial page error cannot replace refreshed rows', () async {
      final h = _PagingHarness();
      final oldPage = h.repo.pages.single;
      final refresh = h.notifier.refresh();
      h.repo.pages.last.complete([buildTestMessage(id: 8)]);
      await h.container.pump();
      h.repo.counts.single.complete(1);
      await refresh;
      oldPage.completeError(StateError('stale initial page'));
      await h.container.pump();
      expect(h.state.messages.single.id, 8);
      expect(h.state.error, isNull);
      expect(h.repo.counts, hasLength(1));
    });

    test(
      'count must finish before load-more; addMessage is preserved',
      () async {
        final h = _PagingHarness();
        h.repo.pages.single.complete([buildTestMessage(id: 50)]);
        await h.container.pump();
        await h.notifier.loadMoreMessages();
        expect(h.repo.pages, hasLength(1));
        expect(h.state.isLoadingInitial, isTrue);
        h.repo.counts.single.complete(100);
        await h.container.pump();
        final more = h.notifier.loadMoreMessages();
        h.notifier.addMessage(buildTestMessage(id: 51));
        h.repo.pages.last.complete([buildTestMessage(id: 49)]);
        await more;
        expect(h.state.messages.map((m) => m.id), [49, 50, 51]);
      },
    );

    test('synchronous initial exception is retained after build', () async {
      final repo = _ControlledRepository();
      when(
        () => repo.getMessagesPaginated(
          any(),
          limit: any(named: 'limit'),
          before: any(named: 'before'),
        ),
      ).thenThrow(StateError('sync'));
      final container = ProviderContainer(
        overrides: [
          messageRepositoryProvider.overrideWithValue(repo),
          messageWindowWatchProvider.overrideWithValue(
            (_, _) => const Stream<List<Message>>.empty(),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(paginatedMessagesProvider(1), (_, _) {});
      expect(
        container.read(paginatedMessagesProvider(1)).isLoadingInitial,
        isTrue,
      );
      await container.pump();
      expect(
        container.read(paginatedMessagesProvider(1)).error?.error,
        isA<StateError>(),
      );
    });

    test('newer refresh wins over an older refresh', () async {
      final h = _PagingHarness();
      await h.initial();
      final first = h.notifier.refresh();
      final second = h.notifier.refresh();
      h.repo.pages[2].complete([buildTestMessage(id: 3)]);
      await h.container.pump();
      h.repo.counts.last.complete(1);
      await second;
      h.repo.pages[1].complete([buildTestMessage(id: 2)]);
      await h.container.pump();
      h.repo.finishCounts(1);
      await first;
      expect(h.state.messages.single.id, 3);
    });

    for (final duringMore in [false, true]) {
      test(
        'repository switch rejects stale ${duringMore ? 'more' : 'initial'} page',
        () async {
          final h = _PagingHarness();
          Future<void>? more;
          if (duringMore) {
            await h.initial();
            more = h.notifier.loadMoreMessages();
          }
          final oldPage = h.repo.pages.last;
          final b = _ControlledRepository();
          h.container.updateOverrides([
            messageRepositoryProvider.overrideWithValue(b),
            messageWindowWatchProvider.overrideWithValue(
              (_, _) => const Stream<List<Message>>.empty(),
            ),
          ]);
          await h.container.pump();
          b.pages.single.complete([buildTestMessage(id: 20)]);
          await h.container.pump();
          b.counts.single.complete(2);
          await h.container.pump();
          oldPage.complete([buildTestMessage(id: 10)]);
          await h.container.pump();
          final countCalls = b.counts.length;
          b.finishCounts(2);
          await more;
          await h.container.pump();
          expect(h.state.messages.map((m) => m.id), [20]);
          expect(countCalls, 1);
        },
      );
    }

    test('page failure settles and retries with the same cursor', () async {
      final h = _PagingHarness();
      await h.initial();
      final more = h.notifier.loadMoreMessages();
      final observed = more.then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );
      h.repo.pages.last.completeError(StateError('page failed'));
      await observed;
      expect(h.state.isLoadingMore, isFalse);
      expect(h.state.error?.error, isA<StateError>());
      expect(h.state.error?.stackTrace, isNotNull);
      expect(h.state.messages.single.id, 50);
      final retry = h.notifier.loadMoreMessages();
      expect(h.state.error, isNull);
      expect(h.repo.pages, hasLength(3));
      expect(h.repo.cursors[2]?.id, h.repo.cursors[1]?.id);
      expect(h.repo.cursors[2]?.createdAt, h.repo.cursors[1]?.createdAt);
      h.repo.pages.last.complete([]);
      await retry;
    });

    test('initial work and duplicate load-more block extra pages', () async {
      final h = _PagingHarness();
      final early = h.notifier.loadMoreMessages();
      final initialCalls = h.repo.pages.length;
      for (final page in h.repo.pages) {
        page.complete([buildTestMessage()]);
      }
      await h.container.pump();
      h.repo.finishCounts(100);
      await early;
      await h.container.pump();
      final first = h.notifier.loadMoreMessages();
      final duplicate = h.notifier.loadMoreMessages();
      final moreCalls = h.repo.pages.length;
      h.repo.pages.last.complete([]);
      await Future.wait([first, duplicate]);
      expect(initialCalls, 1);
      expect(moreCalls, 2);
    });
  });

  test(
    '30 Hermes previews share one bounded query and update together',
    () async {
      final counter = _CountingInterceptor();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(counter),
      );
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final ids = <int>[];
      for (var i = 0; i < 30; i++) {
        final binding = await repository.bindChannel(
          gatewayId: 'preview-gateway',
          localDeviceId: 'preview-device',
          channelId: 'channel-$i',
          displayName: 'Hermes $i',
        );
        ids.add(binding.conversationId);
        await repository.queueText(
          conversationId: binding.conversationId,
          text: '**Last** $i',
        );
      }
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        ],
      );
      addTearDown(container.dispose);
      counter.reset();
      final sub = container.listen(
        hermesConversationPreviewsProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      final previews = await container.read(
        hermesConversationPreviewsProvider.future,
      );
      expect(previews.length, 30);
      expect(previews[ids.last], 'Last 29');
      expect(counter.reads.length, 1);
      expect(counter.totalRows, 30);
      final updated = Completer<void>();
      final updateSub = container.listen(hermesConversationPreviewsProvider, (
        _,
        next,
      ) {
        if (next.value?[ids.first] == 'Changed' && !updated.isCompleted) {
          updated.complete();
        }
      });
      addTearDown(updateSub.close);
      await repository.queueText(conversationId: ids.first, text: '## Changed');
      await updated.future;
    },
  );

  test('Hermes preview uses relay order and localized media labels', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(db);
    final channel = await repository.bindChannel(
      gatewayId: 'media-gateway',
      localDeviceId: 'media-device',
      channelId: 'media-channel',
      displayName: 'Media',
    );
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'Newer by relay',
    );
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'Newer by device',
    );
    final bindings = await db.select(db.hermesMessageBindings).get();
    await (db.update(
      db.hermesMessageBindings,
    )..where((row) => row.id.equals(bindings.first.id))).write(
      HermesMessageBindingsCompanion(
        relayCreatedAtMs: Value(
          DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
        ),
      ),
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(hermesConversationPreviewsProvider, (_, _) {});
    addTearDown(sub.close);
    expect(
      (await container.read(
        hermesConversationPreviewsProvider.future,
      ))[channel.conversationId],
      'Newer by relay',
    );
    const assetId = '11111111-1111-4111-8111-111111111111';
    final now = DateTime.now();
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: assetId,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.voice,
            mimeType: 'audio/ogg',
            displayName: 'voice.ogg',
            localName: '$assetId.uhm',
            state: HermesMediaAssetState.unavailable,
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db
        .into(db.hermesMessageMedia)
        .insert(
          HermesMessageMediaCompanion.insert(
            role: HermesMediaLinkRole.upload,
            messageBindingId: Value(bindings.first.id),
            assetId: assetId,
            assetGeneration: 1,
            channelBindingId: bindings.first.channelBindingId,
            direction: HermesMessageDirection.outbound,
            mediaActionId: const Value(assetId),
            transferState: HermesMediaTransferState.failed,
            cancelState: HermesMediaCancelState.none,
            createdAt: now,
            updatedAt: now,
          ),
        );
    final changed = Completer<void>();
    final updateSub = container.listen(hermesConversationPreviewsProvider, (
      _,
      next,
    ) {
      if (next.value?[channel.conversationId] == 'Voice message' &&
          !changed.isCompleted) {
        changed.complete();
      }
    });
    addTearDown(updateSub.close);
    await (db.update(db.messages)
          ..where((row) => row.id.equals(bindings.first.localMessageId)))
        .write(const MessagesCompanion(content: Value('')));
    await changed.future;
  });

  group('latest preview parity', () {
    final cases = [
      (
        name: 'visual only preview',
        content: '```ui\n{}\n```',
        deleted: false,
        expected: 'Message',
      ),
      (
        name: 'bold preview',
        content: '**bold** text',
        deleted: false,
        expected: 'bold text',
      ),
      (
        name: 'heading preview',
        content: '## Heading',
        deleted: false,
        expected: 'Heading',
      ),
      (
        name: 'visual preview',
        content: 'Before\n\n```ui\n{"type":"chart"}\n```\n\nAfter',
        deleted: false,
        expected: 'Before After',
      ),
      (
        name: 'grapheme preview',
        content: '👩🏽‍💻' * 81,
        deleted: false,
        expected: '${'👩🏽‍💻' * 80}…',
      ),
      (name: 'no messages', content: null, deleted: false, expected: null),
      (
        name: 'empty sent newest',
        content: '   ',
        deleted: false,
        expected: null,
      ),
      (
        name: 'empty newest',
        content: '   ',
        deleted: false,
        expected: 'previous',
      ),
      (
        name: 'newlines',
        content: 'line one\nline two',
        deleted: false,
        expected: 'line one line two',
      ),
      (
        name: 'math preview',
        content:
            r'$3^{200}$ is larger: $\frac{3^{200}}{2^{300}} \approx 130{,}392$',
        deleted: false,
        expected: '3^200 is larger: 3^200/2^300 ≈ 130,392',
      ),
      (
        name: 'long content',
        content: 'a' * 200,
        deleted: false,
        expected: "${'a' * 80}…",
      ),
      (
        name: 'deleted newest',
        content: 'deleted',
        deleted: true,
        expected: 'previous',
      ),
    ];
    for (final sample in cases) {
      test(sample.name, () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final conversation = await insertTestConversation(db);
        if (sample.content != null) {
          await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'previous',
          );
          await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: sample.content!,
            isDeleted: sample.deleted,
            status: sample.name == 'empty newest'
                ? MessageStatus.cancelled
                : MessageStatus.sent,
          );
        }
        final container = ProviderContainer(
          overrides: [
            appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
            messageRepositoryProvider.overrideWithValue(
              MessageRepositoryImpl(db),
            ),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          lastMessagePreviewProvider(conversation.id),
          (_, _) {},
        );
        addTearDown(subscription.close);
        final preview = await container.read(
          lastMessagePreviewProvider(conversation.id).future,
        );
        expect(preview, sample.expected);
        if (sample.name == 'long content') expect(preview!.length, 81);
      });
    }
  });

  for (final status in [MessageStatus.cancelled, MessageStatus.streaming]) {
    test('empty ${status.name} preview does not invent message text', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        status: status,
      );
      final container = ProviderContainer(
        overrides: [
          appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
          messageRepositoryProvider.overrideWithValue(
            MessageRepositoryImpl(db),
          ),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(
        lastMessagePreviewProvider(conversation.id),
        (_, _) {},
      );
      addTearDown(sub.close);
      expect(
        await container.read(
          lastMessagePreviewProvider(conversation.id).future,
        ),
        status == MessageStatus.cancelled ? 'Generation stopped' : null,
      );
    });
  }

  test('stopped preview follows language changes', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: '',
      status: MessageStatus.cancelled,
    );
    AppLocalizations locale = AppLocalizationsEn();
    final localizer = Provider<AppLocalizations>((ref) => locale);
    final container = ProviderContainer(
      overrides: [
        appLocalizationsProvider.overrideWith((ref) => ref.watch(localizer)),
        messageRepositoryProvider.overrideWithValue(MessageRepositoryImpl(db)),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(
      lastMessagePreviewProvider(conversation.id),
      (_, _) {},
    );
    addTearDown(sub.close);
    expect(
      await container.read(lastMessagePreviewProvider(conversation.id).future),
      AppLocalizationsEn().generationStopped,
    );
    locale = AppLocalizationsRu();
    container.invalidate(localizer);
    await container.pump();
    expect(
      container.read(appLocalizationsProvider).generationStopped,
      AppLocalizationsRu().generationStopped,
    );
    expect(
      await container.read(lastMessagePreviewProvider(conversation.id).future),
      AppLocalizationsRu().generationStopped,
    );
  });

  test('latest preview reads bounded rows on open and write', () async {
    final counter = _CountingInterceptor();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(counter),
    );
    addTearDown(db.close);
    final ids = <int>[];
    for (var i = 0; i < 30; i++) {
      final conversation = await insertTestConversation(db);
      ids.add(conversation.id);
      await db.batch((batch) {
        batch.insertAll(db.messages, [
          for (var j = 0; j < 40; j++)
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'message $j',
              role: MessageRole.user,
              status: MessageStatus.sent,
            ),
        ]);
      });
    }
    final container = ProviderContainer(
      overrides: [
        messageRepositoryProvider.overrideWithValue(MessageRepositoryImpl(db)),
        appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        databaseProvider.overrideWithValue(db),
      ],
    );
    addTearDown(container.dispose);
    counter.reset();
    for (final id in ids) {
      final subscription = container.listen(
        lastMessagePreviewProvider(id),
        (_, _) {},
      );
      addTearDown(subscription.close);
    }
    await Future.wait([
      for (final id in ids)
        container.read(lastMessagePreviewProvider(id).future),
    ]);
    final openRows = counter.totalRows;
    final openQueries = counter.reads.length;

    counter.reset();
    final queriesDone = counter.waitForQueries(30);
    final changed = Completer<void>();
    final subscription = container.listen(
      lastMessagePreviewProvider(ids.first),
      (_, next) {
        if (next.asData?.value == 'appended' && !changed.isCompleted) {
          changed.complete();
        }
      },
    );
    addTearDown(subscription.close);
    // Insert directly: the fixture helper also SELECTs the inserted row.
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: ids.first,
            content: 'appended',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          ),
        );
    await queriesDone.timeout(const Duration(seconds: 5));
    await changed.future.timeout(const Duration(seconds: 5));
    await container.pump();
    final writeRows = counter.totalRows;
    stdout.writeln('preview open: queries=$openQueries rows=$openRows');
    stdout.writeln(
      'preview write: queries=${counter.reads.length} rows=$writeRows',
    );
    expect(openRows, 30);
    expect(
      openRows,
      lessThan(100),
      reason: 'Old full-history behaviour returned 1,200 rows.',
    );
    expect(writeRows, lessThanOrEqualTo(30));
  });

  test('per-chat ledger total survives first conversation sync', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await db
        .into(db.conversations)
        .insertReturning(ConversationsCompanion.insert(title: 'Pre-sync cost'));
    final message = await db
        .into(db.messages)
        .insertReturning(
          MessagesCompanion.insert(
            conversationId: conversation.id,
            content: 'answer',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            cost: const Value(0.03),
            searchCost: const Value(0.003),
          ),
        );
    final costRepository = CostEventRepository(db);
    await costRepository.recordCostEvent(
      apiKeyHash: 'key',
      modelId: 'openai/gpt-4o',
      cost: 0.01,
      searchCost: 0.001,
      conversationLocalId: conversation.id,
      generationId: 'generation-before-sync-1',
    );
    await costRepository.recordCostEvent(
      apiKeyHash: 'key',
      modelId: 'openai/gpt-4o',
      cost: 0.02,
      searchCost: 0.002,
      conversationLocalId: conversation.id,
      generationId: 'generation-before-sync-2',
    );
    expect(
      await MessageRepositoryImpl(db).getConversationCost(conversation.id),
      closeTo(0.03, 0.000001),
    );
    expect(
      await costRepository.getConversationCost(
        'not-synced-yet',
        localConversationId: conversation.id,
      ),
      closeTo(0.03, 0.000001),
    );

    final queueManager = SyncQueueManager(db);
    final queueId = await queueManager.enqueue(
      entityType: 'conversation',
      entityId: conversation.id,
      operation: SyncOperation.create,
    );
    const conversationSyncId = 'conversation-sync-id';
    expect(
      await queueManager.reserveCreateSyncId(
        queueId: queueId,
        entityType: 'conversation',
        entityId: conversation.id,
        localRevision: conversation.localRevision,
        syncId: conversationSyncId,
      ),
      isTrue,
    );

    final events = await db.select(db.costEvents).get();
    expect(events.map((event) => event.conversationSyncId).toSet(), {
      conversationSyncId,
    });
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        costEventRepositoryProvider.overrideWithValue(costRepository),
      ],
    );
    addTearDown(container.dispose);

    expect(
      await container.read(conversationCostProvider(conversation.id).future),
      closeTo(0.03, 0.000001),
    );
    expect(
      await container.read(
        conversationSearchCostProvider(conversation.id).future,
      ),
      closeTo(0.003, 0.000001),
    );
    expect(message.cost, 0.03);
  });

  test('an empty chat receives its first rows live', () async {
    // A new chat's screen loads the conversation before the runtime writes
    // the turn's rows; the empty first page must still watch for them.
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final container = ProviderContainer(
      overrides: [
        messageRepositoryProvider.overrideWithValue(MessageRepositoryImpl(db)),
        appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        databaseProvider.overrideWithValue(db),
      ],
    );
    addTearDown(container.dispose);
    final loaded = Completer<void>();
    final received = Completer<void>();
    final subscription = container.listen(
      paginatedMessagesProvider(conversation.id),
      (_, next) {
        if (!next.isLoadingInitial && !loaded.isCompleted) loaded.complete();
        if (next.messages.length == 2 && !received.isCompleted) {
          received.complete();
        }
      },
      fireImmediately: true,
    );
    addTearDown(subscription.close);
    await loaded.future.timeout(const Duration(seconds: 1));
    expect(
      container.read(paginatedMessagesProvider(conversation.id)).messages,
      isEmpty,
    );

    final user = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'First prompt',
    );
    final answer = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: '',
      role: MessageRole.assistant,
      status: MessageStatus.streaming,
    );

    await received.future.timeout(
      const Duration(seconds: 1),
      onTimeout: () => fail('Rows written after an empty first page were lost'),
    );
    final state = container.read(paginatedMessagesProvider(conversation.id));
    expect(state.messages.map((message) => message.id), [user.id, answer.id]);
    expect(state.hasMoreMessages, isFalse);
  });

  test('paginated provider includes a late old message', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await db
        .into(db.conversations)
        .insertReturning(ConversationsCompanion.insert(title: 'Paging'));
    final base = DateTime.utc(2026, 9, 8, 12);
    final oldest = await db
        .into(db.messages)
        .insertReturning(
          MessagesCompanion.insert(
            conversationId: conversation.id,
            content: 'Oldest at first read',
            role: MessageRole.user,
            status: MessageStatus.sent,
            createdAt: Value(base),
          ),
        );
    for (var i = 0; i < 50; i++) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'Recent $i',
              role: MessageRole.user,
              status: MessageStatus.sent,
              createdAt: Value(base.add(Duration(minutes: i + 1))),
            ),
          );
    }
    final container = ProviderContainer(
      overrides: [
        messageRepositoryProvider.overrideWithValue(MessageRepositoryImpl(db)),
        appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        databaseProvider.overrideWithValue(db),
      ],
    );
    addTearDown(container.dispose);
    final initialLoaded = Completer<void>();
    final subscription = container.listen(
      paginatedMessagesProvider(conversation.id),
      (_, next) {
        if (next.messages.length == 50 && !initialLoaded.isCompleted) {
          initialLoaded.complete();
        }
      },
      fireImmediately: true,
    );
    addTearDown(subscription.close);
    await initialLoaded.future.timeout(const Duration(seconds: 1));
    final lateOld = await db
        .into(db.messages)
        .insertReturning(
          MessagesCompanion.insert(
            conversationId: conversation.id,
            content: 'Arrived late but is old',
            role: MessageRole.user,
            status: MessageStatus.sent,
            createdAt: Value(base.subtract(const Duration(minutes: 1))),
          ),
        );

    await container
        .read(paginatedMessagesProvider(conversation.id).notifier)
        .loadMoreMessages();

    final state = container.read(paginatedMessagesProvider(conversation.id));
    expect(state.messages, hasLength(52));
    expect(state.messages.take(2).map((message) => message.id), [
      lateOld.id,
      oldest.id,
    ]);
  });

  test(
    '500 rows keep a live reply while older pages and a search target load',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final base = DateTime.utc(2025, 1, 1);
      await db.batch((batch) {
        batch.insertAll(db.messages, [
          for (var i = 0; i < 500; i++)
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'Message $i',
              role: MessageRole.user,
              status: MessageStatus.sent,
              createdAt: Value(base.add(Duration(minutes: i))),
            ),
        ]);
      });
      final ids =
          (await (db.select(
                db.messages,
              )..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get())
              .map((message) => message.id)
              .toList();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          messageRepositoryProvider.overrideWithValue(
            MessageRepositoryImpl(db),
          ),
        ],
      );
      addTearDown(container.dispose);
      final initial = Completer<void>();
      final sub = container.listen(paginatedMessagesProvider(conversation.id), (
        _,
        state,
      ) {
        if (!state.isLoadingInitial && !initial.isCompleted) initial.complete();
      });
      addTearDown(sub.close);
      await initial.future.timeout(const Duration(seconds: 3));
      final notifier = container.read(
        paginatedMessagesProvider(conversation.id).notifier,
      );
      Future<void> waitFor(
        bool Function(PaginatedMessagesState state) matches,
      ) async {
        if (matches(
          container.read(paginatedMessagesProvider(conversation.id)),
        )) {
          return;
        }
        final done = Completer<void>();
        final listener = container.listen(
          paginatedMessagesProvider(conversation.id),
          (_, next) {
            if (matches(next) && !done.isCompleted) done.complete();
          },
        );
        try {
          await done.future.timeout(const Duration(seconds: 3));
        } finally {
          listener.close();
        }
      }

      expect(
        container.read(paginatedMessagesProvider(conversation.id)).messages,
        hasLength(50),
      );

      final loadingOlder = notifier.loadMoreMessages();
      final reply = await db
          .into(db.messages)
          .insertReturning(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'Live reply',
              role: MessageRole.assistant,
              status: MessageStatus.streaming,
              createdAt: Value(base.add(const Duration(minutes: 501))),
            ),
          );
      await loadingOlder;
      await waitFor((state) => state.messages.any((m) => m.id == reply.id));
      var state = container.read(paginatedMessagesProvider(conversation.id));
      expect(state.messages.map((message) => message.id), contains(reply.id));
      expect(
        state.messages.map((message) => message.id).toSet().length,
        state.messages.length,
      );

      await (db.update(db.messages)..where((t) => t.id.equals(reply.id))).write(
        const MessagesCompanion(content: Value('Live reply growing')),
      );
      await waitFor(
        (state) => state.messages.any(
          (m) => m.id == reply.id && m.content == 'Live reply growing',
        ),
      );

      expect(await notifier.loadUntilMessage(ids[10]), isTrue);
      await container.pump();
      state = container.read(paginatedMessagesProvider(conversation.id));
      expect(state.messages.first.id, ids.first);
      expect(state.messages.last.id, reply.id);
      expect(state.messages.last.status, MessageStatus.streaming);
      expect(
        state.messages.map((message) => message.id).toSet().length,
        state.messages.length,
      );

      await (db.update(db.messages)..where((t) => t.id.equals(ids[475]))).write(
        const MessagesCompanion(content: Value('Edited in place')),
      );
      await (db.update(db.messages)..where((t) => t.id.equals(ids[476]))).write(
        const MessagesCompanion(isDeleted: Value(true)),
      );
      await (db.update(db.messages)..where((t) => t.id.equals(reply.id))).write(
        const MessagesCompanion(status: Value(MessageStatus.sent)),
      );
      await waitFor(
        (state) =>
            state.messages.any(
              (m) => m.id == ids[475] && m.content == 'Edited in place',
            ) &&
            !state.messages.any((m) => m.id == ids[476]),
      );
      state = container.read(paginatedMessagesProvider(conversation.id));
      expect(
        state.messages.singleWhere((m) => m.id == ids[475]).content,
        'Edited in place',
      );
      expect(state.messages.map((m) => m.id), isNot(contains(ids[476])));
      expect(state.messages, hasLength(500));
    },
  );
}

class _CountingInterceptor extends QueryInterceptor {
  final reads = <({String statement, int rows})>[];
  Completer<void>? _queriesDone;
  int _expectedQueries = 0;

  int get totalRows => reads.fold(0, (sum, read) => sum + read.rows);

  void reset() {
    reads.clear();
    _queriesDone = null;
    _expectedQueries = 0;
  }

  Future<void> waitForQueries(int count) {
    _expectedQueries = count;
    _queriesDone = Completer<void>();
    return _queriesDone!.future;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    if (RegExp(
      r'\bFROM\s+"?messages"?\b',
      caseSensitive: false,
    ).hasMatch(statement)) {
      reads.add((statement: statement, rows: result.length));
      if (reads.length >= _expectedQueries &&
          _queriesDone != null &&
          !_queriesDone!.isCompleted) {
        _queriesDone!.complete();
      }
    }
    return result;
  }
}

class _ControlledRepository extends Mock implements MessageRepository {
  final pages = <Completer<List<Message>>>[];
  final counts = <Completer<int>>[];
  final cursors = <MessagePageCursor?>[];

  _ControlledRepository() {
    when(
      () => getMessagesPaginated(
        any(),
        limit: any(named: 'limit'),
        before: any(named: 'before'),
      ),
    ).thenAnswer((invocation) {
      expect(invocation.positionalArguments.single, 1);
      expect(invocation.namedArguments[#limit], 50);
      cursors.add(invocation.namedArguments[#before] as MessagePageCursor?);
      final page = Completer<List<Message>>();
      pages.add(page);
      return page.future;
    });
    when(() => getMessageCount(any())).thenAnswer((_) {
      final count = Completer<int>();
      counts.add(count);
      return count.future;
    });
  }

  void finishCounts(int total) {
    for (final count in counts) {
      if (!count.isCompleted) count.complete(total);
    }
  }
}

class _PagingHarness {
  final repo = _ControlledRepository();
  late final ProviderContainer container;
  late final ProviderSubscription<PaginatedMessagesState> subscription;

  _PagingHarness() {
    container = ProviderContainer(
      overrides: [
        messageRepositoryProvider.overrideWithValue(repo),
        messageWindowWatchProvider.overrideWithValue(
          (_, _) => const Stream<List<Message>>.empty(),
        ),
      ],
    );
    addTearDown(container.dispose);
    subscription = container.listen(paginatedMessagesProvider(1), (_, _) {});
  }

  PaginatedMessagesNotifier get notifier =>
      container.read(paginatedMessagesProvider(1).notifier);
  PaginatedMessagesState get state =>
      container.read(paginatedMessagesProvider(1));

  Future<void> initial() async {
    repo.pages.single.complete([buildTestMessage(id: 50)]);
    await container.pump();
    repo.counts.single.complete(100);
    await container.pump();
  }
}
