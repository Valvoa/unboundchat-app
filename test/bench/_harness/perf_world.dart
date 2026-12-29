// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide Column;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import 'perf_fixtures.dart';
import 'perf_metrics.dart';

/// Owns both databases: the measured one and the shared override helper's
/// unused database. No canned stream overrides touch measured providers.
class PerfWorld {
  PerfWorld._(
    this.db,
    this.extraDb,
    this.queries,
    this.seed,
    this.service,
    this.overrides,
  );
  final AppDatabase db;
  final AppDatabase extraDb;
  final PerfQueries queries;
  final PerfSeed seed;
  final MockChatStreamingService service;
  final List<Override> overrides;

  static Future<PerfWorld> create(PerfFixture fixture) async {
    final queries = PerfQueries();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(queries),
    );
    final service = MockChatStreamingService();
    final setup = createTestOverrides(chatStreamingService: service);
    try {
      final seed = await fixture.seed(db);
      final readback = await readPerfSeed(db);
      for (final entry in seed.totals.entries) {
        expect(readback[entry.key], hasLength(entry.value));
      }
      queries.reset();
      return PerfWorld._(db, setup.db, queries, seed, service, [
        ...setup.overrides.where((o) => o.origin != databaseProvider),
        databaseProvider.overrideWithValue(db),
        messageRepositoryProvider.overrideWithValue(MessageRepositoryImpl(db)),
        attachmentRepositoryProvider.overrideWithValue(
          AttachmentRepository(db),
        ),
        chatNowProvider.overrideWithValue(
          perfBaseTime.add(const Duration(days: 1)),
        ),
      ]);
    } catch (error) {
      await db.close();
      await setup.db.close();
      rethrow;
    }
  }

  Future<void> close() async {
    await db.close();
    await extraDb.close();
  }
}

/// Waits on provider readiness, never on a performance count. Pumped time is
/// fixed; the finite frame cap makes absent results fail instead of hanging.
Future<void> _ready(WidgetTester tester, bool Function() ready) async {
  for (var frame = 0; frame < 200; frame++) {
    await tester.pump(const Duration(milliseconds: 20));
    if (ready()) return;
  }
  fail('Offline workload readiness timed out after 200 frames');
}

Future<List<Map<String, Object>>> runPerfWorkload(
  WidgetTester tester,
  PerfFixture fixture,
) async {
  await initTestPreferences();
  final previousDesktop = PlatformUI.debugIsDesktopOverride;
  PlatformUI.debugIsDesktopOverride = true;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = previousDesktop);
  tester.view.physicalSize = const Size(1000, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final root = GlobalKey();
  final builds = PerfBuilds(root);
  final records = <Map<String, Object>>[];
  int? idleFrameUs;
  final tickFrameUs = <int>[];
  // A separate DB/container keeps cold listeners out of the mount cache.
  final cold = (await tester.runAsync(() => PerfWorld.create(fixture)))!;
  final container = ProviderContainer(overrides: cold.overrides);
  final subscriptions = <ProviderSubscription<dynamic>>[];
  try {
    final previews = [
      for (final id in cold.seed.conversationIds)
        lastMessagePreviewProvider(id),
    ];
    final history = messagesProvider(cold.seed.conversationId);
    final files = [
      for (final id in cold.seed.messageIds) messageAttachmentsProvider(id),
    ];
    for (final provider in [...previews, history, ...files]) {
      subscriptions.add(container.listen(provider, (_, _) {}));
    }
    await _ready(
      tester,
      () => [
        ...previews,
        history,
        ...files,
      ].every((p) => container.read(p).hasValue),
    );
    for (var i = 0; i < previews.length; i++) {
      expect(
        container.read(previews[i]).requireValue,
        fixture.content(i + 1, fixture.messagesPerConversation - 1),
      );
    }
    expect(
      container.read(history).requireValue.map((m) => m.id),
      cold.seed.messageIds,
    );
    for (var i = 0; i < files.length; i++) {
      expect(
        container.read(files[i]).requireValue,
        hasLength(i.isEven ? fixture.attachmentsPerUser : 0),
      );
    }
    records.add(
      perfReport(
        fixture,
        'coldListeners',
        cold.queries.snapshot(),
        builds.snapshot(),
      ),
    );
  } finally {
    for (final sub in subscriptions) {
      sub.close();
    }
    container.dispose();
    // Drift schedules cache eviction on the fake test clock.
    await tester.pump(const Duration(milliseconds: 200));
    await tester.runAsync(cold.close);
  }

  final world = (await tester.runAsync(() => PerfWorld.create(fixture)))!;
  final scroll = ChatScrollController(
    scrollTargetMessageId: null,
    onScrolledToTarget: () {},
    reduceMotion: () => true,
  );
  StreamingSession? session;
  try {
    builds.install();
    await tester.pumpWidget(
      createTestApp(
        overrides: world.overrides,
        child: MediaQuery(
          data: const MediaQueryData(
            size: Size(1000, 800),
            disableAnimations: true,
            textScaler: TextScaler.noScaling,
          ),
          child: Scaffold(
            body: SizedBox(key: root, child: _History(world.seed, scroll)),
          ),
        ),
      ),
    );
    final mounted = ProviderScope.containerOf(
      tester.element(find.byType(_History)),
    );
    await _ready(tester, () {
      final history = mounted.read(messagesProvider(world.seed.conversationId));
      if (!history.hasValue ||
          find.byType(ChatMessageList).evaluate().isEmpty) {
        return false;
      }
      final bubbles = find.byType(MessageBubble).evaluate();
      return bubbles.isNotEmpty &&
          bubbles.every((element) {
            final bubble = element.widget as MessageBubble;
            return mounted
                .read(messageAttachmentsProvider(bubble.message.id))
                .hasValue;
          });
    });
    // Fixed final frames include builds caused by the ready provider results.
    await tester.pump(const Duration(milliseconds: 120));
    expect(
      mounted
          .read(messagesProvider(world.seed.conversationId))
          .requireValue
          .map((m) => m.id),
      world.seed.messageIds,
    );
    expect(
      find.text(
        fixture.content(1, fixture.messagesPerConversation - 1),
        findRichText: true,
      ),
      findsWidgets,
    );
    records.add(
      perfReport(fixture, 'mount', world.queries.snapshot(), builds.snapshot()),
    );

    // Stopwatch measures the build/pump wall time in this test binding.
    // It is a noisy proxy for a device frame, so only a wide limit is useful.
    final idleWatch = Stopwatch()..start();
    await tester.pump();
    idleWatch.stop();
    idleFrameUs = idleWatch.elapsedMicroseconds;

    world.queries.reset();
    builds.reset();
    session = StreamingSession(
      conversationId: world.seed.conversationId,
      assistantMessageId: fixture.messageTotal + 1,
      model: testModelGpt4o,
    );
    when(
      () => world.service.getSession(world.seed.conversationId),
    ).thenReturn(session);
    mounted
        .read(chatStreamingControllerProvider.notifier)
        .bind(world.seed.conversationId);
    await tester.pump();
    builds.reset();
    world.queries.reset();
    for (var i = 1; i <= 10; i++) {
      final content = 'Synthetic stream update $i.';
      session.updateContent(content);
      await tester.pump();
      final tickWatch = Stopwatch()..start();
      await tester.pump(const Duration(milliseconds: 120));
      tickWatch.stop();
      tickFrameUs.add(tickWatch.elapsedMicroseconds);
      expect(
        mounted.read(chatStreamingControllerProvider).streamingContent,
        content,
      );
      expect(
        tester
            .widget<StreamingIndicator>(find.byType(StreamingIndicator))
            .streamingContent,
        content,
      );
      expect(
        find.descendant(
          of: find.byType(StreamingIndicator),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is RichText &&
                widget.text.toPlainText(includePlaceholders: false) == content,
          ),
        ),
        findsOneWidget,
      );
    }
    records.add(
      perfReport(
        fixture,
        'streamUpdates',
        world.queries.snapshot(),
        builds.snapshot(),
        timing: {
          'kind': 'testBindingPumpWallTime',
          'beforeIdleFrameUs': idleFrameUs,
          'afterTickMedianUs': (tickFrameUs.toList()..sort())[5],
          'afterTickMaxUs': tickFrameUs.reduce((a, b) => a > b ? a : b),
        },
      ),
    );
    mounted.read(chatStreamingControllerProvider.notifier).reset();
  } finally {
    try {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
    } finally {
      builds.dispose();
      session?.dispose();
      scroll.dispose();
      await tester.runAsync(world.close);
    }
  }
  return records;
}

class _History extends ConsumerWidget {
  const _History(this.seed, this.scroll);
  final PerfSeed seed;
  final ChatScrollController scroll;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final history = ref.watch(messagesProvider(seed.conversationId));
    return history.when(
      loading: () => const SizedBox.shrink(),
      error: (error, stack) => ErrorWidget(error),
      data: (messages) => ChatMessageList(
        messages: messages,
        conversationId: seed.conversationId,
        scroll: scroll,
        highlightQuery: null,
        searchNavigationTarget: null,
        onMessagesComputed: (_) {},
        onTapImage: (_) {},
        onRetryFailedAssistant: (_) {},
        onDeleteMessage: (_) async {},
        onRegenerateAssistant: (_) {},
        onEditUserMessage: (_) {},
        historyActionsEnabled: true,
        onRefineResearch: (_, _) {},
        onResumeAgentRun: (_, _) async {},
      ),
    );
  }
}
