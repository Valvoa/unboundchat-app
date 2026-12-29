// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'dart:async';
import 'dart:io';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:unboundchat/features/chat/presentation/helpers/search_message_text.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_catch_up_indicator.dart';

import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../helpers/fake_sync_server.dart';
import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/fake_agent_runtime_facade.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_code_highlight.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/widgets.dart' as widgets;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status_provider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

// The same file runs unchanged in 1.5.170. Timings are receipts, never gates.
const _assertQuiet = bool.fromEnvironment(
  'TYPING_ASSERT_QUIET',
  defaultValue: true,
);
const _body = r'''# Representative saved reply
Some **bold** and _italic_ text, [a link](https://example.com) and $\frac{a}{b}$.
- Read the notes
- Check the next step

```dart
final value = 42;
```
''';

class _Queries extends QueryInterceptor {
  final counts = <String, int>{};
  int micros = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final kind = statement.contains('activity_at')
        ? 'list_projection'
        : statement.contains('hermes_reply_target')
        ? 'hermes_transcript'
        : statement.replaceAll('"', '').startsWith('SELECT * FROM messages')
        ? 'transcript'
        : statement.contains('media_kind')
        ? 'hermes_previews'
        : statement.contains('hermes_outbox_items')
        ? 'hermes_delivery'
        : statement.contains('has_prompt')
        ? 'hermes_unread'
        : statement.contains('last_read_at') &&
              statement.contains("c.kind = 'local'")
        ? 'local_unread'
        : statement
              .replaceAll('"', '')
              .startsWith('SELECT * FROM conversations')
        ? 'conversation_record'
        : 'other';
    counts.update(kind, (n) => n + 1, ifAbsent: () => 1);
    final timer = Stopwatch()..start();
    final result = await executor.runSelect(statement, args);
    micros += timer.elapsedMicroseconds;
    return result;
  }

  void clear() {
    counts.clear();
    micros = 0;
  }
}

final class _Updates extends ProviderObserver {
  final counts = <String, int>{};
  @override
  void didUpdateProvider(
    ProviderObserverContext context,
    Object? previousValue,
    Object? newValue,
  ) {
    final provider = context.provider;
    final kind = provider == conversationsProvider
        ? 'conversations'
        : provider.runtimeType.toString();
    counts.update(kind, (n) => n + 1, ifAbsent: () => 1);
  }
}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

class _Unlocked extends AppLockService {
  @override
  AppLockState build() => const AppLockState(
    isLocked: false,
    isResolved: true,
    authenticationAvailabilityKnown: true,
  );
}

class _MissingBlobs extends Mock implements RemoteBlobStore {
  int reads = 0;
  @override
  Future<bool> ensureAvailable() async => true;
  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    reads++;
    throw RemoteBlobStoreException.fromDownloadError(
      const FormatException('representative missing blob'),
      status: 404,
    );
  }
}

Future<({AttachmentSyncService service, _MissingBlobs blobs, Directory root})>
_attachmentCycle(AppDatabase db, int conversationId) async {
  final previous = PathProviderPlatform.instance;
  final root = await Directory('build').createTemp('typing-attachment-');
  AppDirectories.clearCache();
  PathProviderPlatform.instance = _Paths(root.absolute.path);
  await AppDirectories.getAttachmentsDirectory(identity: db.localDataIdentity);
  addTearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });
  final auth = MockSyncAuthService();
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.userId).thenReturn('user-1');
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);
  when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
  final encryption = MockSyncEncryptionService();
  when(() => encryption.isInitialized).thenReturn(true);
  // Holds record the actual key identity even for non-decryption failures.
  when(
    () => encryption.downloadRecoveryKeyRef(),
  ).thenAnswer((_) async => 'typing-key-v1');
  registerFallbackValue(
    EncryptedSyncData(encryptedContent: 'fixture', nonce: 'fixture'),
  );
  registerFallbackValue(
    SyncCiphertextContext(
      ownerUserId: 'fixture',
      recordType: 'fixture',
      recordId: 'fixture',
      revision: 1,
    ),
  );
  when(
    () => encryption.decryptAttachmentMetadata(
      any(),
      context: any(named: 'context'),
    ),
  ).thenAnswer(
    (_) async => {
      'file_name': 'representative.txt',
      'type': 'document',
      'file_size': 24,
    },
  );
  await (db.update(db.conversations)..where((t) => t.id.equals(conversationId)))
      .write(const ConversationsCompanion(syncId: Value('typing-parent')));
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: conversationId,
          role: MessageRole.user,
          status: MessageStatus.sent,
          content: 'Representative attachment parent',
          syncId: const Value('typing-parent-message'),
        ),
      );
  final server = FakeSyncServer.entitled();
  final client = server.newClient(userId: 'user-1');
  final adapter = FakeSupabaseAdapter(client);
  await client.push(
    type: SyncEntityType.conversation,
    batch: [buildEncryptedRow(syncId: 'typing-parent')],
  );
  await client.push(
    type: SyncEntityType.message,
    batch: [
      buildEncryptedRow(
        syncId: 'typing-parent-message',
        parentSyncId: 'typing-parent',
      ),
    ],
  );
  await adapter.from('sync_attachments').upsert({
    'user_id': 'user-1',
    'sync_id': 'typing-attachment',
    'message_sync_id': 'typing-parent-message',
    'encrypted_metadata': 'fixture',
    'nonce': 'fixture',
    'storage_path': 'user-1/typing-attachment/file.bin',
    'file_size': 24,
    'is_deleted': false,
    'revision': 1,
  });
  final blobs = _MissingBlobs();
  final service = AttachmentSyncService(
    db: db,
    encryption: encryption,
    auth: auth,
    supabase: adapter,
    blobStore: blobs,
    legacyBlobStore: blobs,
    now: () => DateTime.utc(2026, 10, 23),
    packageInfoLoader: () async => PackageInfo(
      appName: 'UnboundChat',
      packageName: 'test',
      version: 'typing-v1',
      buildNumber: '1',
    ),
  );
  // Seed the durable hold through the real failure path before measuring an
  // unchanged background cycle. Key, policy, version and remote bytes are fixed.
  final held = await service.syncAttachments(allowUploads: false);
  expect(held.degraded, isTrue, reason: held.error);
  expect(blobs.reads, 2);
  expect(await db.select(db.syncState).get(), hasLength(1));
  return (service: service, blobs: blobs, root: root);
}

const _openBenchmark = bool.fromEnvironment('OPEN_BENCH');

void main() {
  for (final messageCount in (_openBenchmark ? [3, 50, 200, 600] : [300])) {
    for (final hermes in [false, true]) {
      testWidgets('typing with background writes: hermes=$hermes messages=$messageCount', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = const Size(412, 892);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetViewInsets);
        await initTestPreferences();
        // Complete syntax-worker startup before measuring background sync.
        await tester.runAsync(() async {
          await CodeHighlightCache.shared.highlight(
            'final value = 42;\n',
            'dart',
          );
          await CodeHighlightCache.shared.highlight(
            'final value = 42;',
            'dart',
          );
        });
        final defaults = createTestOverrides();
        addTearDown(defaults.db.close);
        final queries = _Queries();
        final db = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(queries),
        );
        addTearDown(db.close);
        final repository = DriftHermesMessengerRepository(db);
        final binding = await repository.bindChannel(
          gatewayId: 'typing-gateway',
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          channelId: 'typing-channel',
          displayName: 'Representative agent',
        );
        final channelRow =
            await (db.select(db.hermesChannelBindings)..where(
                  (t) => t.conversationId.equals(binding.conversationId),
                ))
                .getSingle();
        await db
            .into(db.hermesGatewayAccounts)
            .insert(
              HermesGatewayAccountsCompanion.insert(
                gatewayId: 'unrelated-gateway',
                localDeviceId: '22222222-2222-4222-8222-222222222222',
              ),
            );
        final local = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Local typing chat',
                createdAt: Value(DateTime.utc(2026)),
                updatedAt: Value(DateTime.utc(2026)),
              ),
            );
        final active = hermes ? binding.conversationId : local;
        final background = <int>[];
        await db.transaction(() async {
          for (var i = 0; i < 28; i++) {
            final id = await db
                .into(db.conversations)
                .insert(
                  ConversationsCompanion.insert(
                    title: 'Representative saved chat $i',
                    createdAt: Value(DateTime.utc(2026)),
                    updatedAt: Value(DateTime.utc(2026)),
                  ),
                );
            background.add(id);
            await db
                .into(db.messages)
                .insert(
                  MessagesCompanion.insert(
                    conversationId: id,
                    role: MessageRole.assistant,
                    status: MessageStatus.sent,
                    content: _body * 12,
                    // Local list order follows message time, not updatedAt.
                    // Keep the observed row mounted before and after the burst.
                    createdAt: Value(
                      i == 19
                          ? DateTime.utc(2026, 1, 2, 0, 0, 19)
                          : DateTime.utc(2026),
                    ),
                  ),
                );
          }
          for (var i = 0; i < messageCount; i++) {
            final id = await db
                .into(db.messages)
                .insert(
                  MessagesCompanion.insert(
                    conversationId: active,
                    role: i.isEven ? MessageRole.user : MessageRole.assistant,
                    status: MessageStatus.sent,
                    content: 'Representative message $i\n$_body',
                    createdAt: Value(
                      DateTime.utc(2026).add(Duration(seconds: i)),
                    ),
                  ),
                );
            if (hermes) {
              final messageBindingId = await db
                  .into(db.hermesMessageBindings)
                  .insert(
                    HermesMessageBindingsCompanion.insert(
                      channelBindingId: channelRow.id,
                      localMessageId: id,
                      author: i.isEven
                          ? HermesMessageAuthor.user
                          : HermesMessageAuthor.assistant,
                      direction: i.isEven
                          ? HermesMessageDirection.outbound
                          : HermesMessageDirection.inbound,
                      relayMessageId: Value('typing-message-$i'),
                      sequence: Value(i + 1),
                    ),
                  );
              if (i.isOdd) {
                await db
                    .into(db.hermesMessageRichStates)
                    .insert(
                      HermesMessageRichStatesCompanion.insert(
                        messageBindingId: Value(messageBindingId),
                        textFormat: const Value(HermesTextFormat.markdown),
                      ),
                    );
              }
            }
          }
        });
        final attachment = await tester.runAsync(
          () => _attachmentCycle(db, background.first),
        );
        // An idle local engine; startup disk migrations are not a sync write.
        final facade = FakeAgentRuntimeFacade();
        addTearDown(facade.dispose);
        final statuses = HermesTransientStatusStore();
        addTearDown(statuses.dispose);
        final overrides = {
          for (final o in defaults.overrides) o.origin: o,
          // This is a legacy connector fixture with no authenticated profile.
          cachedAgentProfilesProvider: cachedAgentProfilesProvider
              .overrideWithValue(const {}),
          databaseProvider: databaseProvider.overrideWithValue(db),
          appLocalizationsProvider: appLocalizationsProvider.overrideWithValue(
            lookupAppLocalizations(const Locale('en')),
          ),
          appLockServiceProvider: appLockServiceProvider.overrideWith(
            _Unlocked.new,
          ),
          agentRuntimeFacadeProvider: agentRuntimeFacadeProvider
              .overrideWithValue(facade),
          runtimeComposerSkillsProvider: runtimeComposerSkillsProvider
              .overrideWith((_) => Stream.value(const [])),
          conversationRepositoryProvider: conversationRepositoryProvider
              .overrideWithValue(ConversationRepositoryImpl(db)),
          messageRepositoryProvider: messageRepositoryProvider
              .overrideWithValue(MessageRepositoryImpl(db)),
          hermesMessengerRepositoryProvider: hermesMessengerRepositoryProvider
              .overrideWithValue(repository),
          hermesRichMessengerRepositoryProvider:
              hermesRichMessengerRepositoryProvider.overrideWithValue(
                repository,
              ),
          hermesTransientStatusStoreProvider: hermesTransientStatusStoreProvider
              .overrideWithValue(statuses),
        }.values.toList();
        final updates = _Updates();
        // Use an outer container to observe without changing production widgets.
        final container = ProviderContainer(
          overrides: overrides,
          observers: [updates],
        );
        var containerDisposed = false;
        addTearDown(() {
          if (!containerDisposed) container.dispose();
        });
        try {
          late NavigatorState navigator;
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: createTestApp(
                navigatorObservers: [DiagnosticNavigationObserver('workspace')],
                overrides: const [],
                child: Builder(
                  builder: (context) {
                    navigator = Navigator.of(context);
                    return const ConversationsListScreen();
                  },
                ),
              ),
            ),
          );
          Future<void> frames([int count = 8]) async {
            for (var i = 0; i < count; i++) {
              await tester.pump(const Duration(milliseconds: 50));
            }
          }

          await frames(25);
          expect(tester.takeException(), isNull);
          expect(find.text('Representative saved chat 19'), findsOneWidget);
          SearchMessageTextCache.computations = 0;
          HermesMessageHistory.envelopeComputations = 0;
          var searchOnOpen = 0;
          var envelopeOnOpen = 0;
          final openClock = Stopwatch()..start();
          var openUs = 0;
          var firstCount = 0;
          if (_openBenchmark) {
            AppLogger.instance.installSessionSink((line) {
              if (line.contains('event=chat.open_frame.ok')) {
                openUs = openClock.elapsedMicroseconds;
                searchOnOpen = SearchMessageTextCache.computations;
                envelopeOnOpen = HermesMessageHistory.envelopeComputations;
                firstCount = int.parse(
                  RegExp(r'firstMessageCount=(\d+)').firstMatch(line)![1]!,
                );
              }
            });
            addTearDown(AppLogger.instance.clearSessionSink);
          }
          unawaited(
            navigator.push(
              MaterialPageRoute<void>(
                settings: RouteSettings(name: '/chat/$active'),
                builder: (_) => ChatScreen(conversationId: active),
              ),
            ),
          );
          if (!_openBenchmark) {
            tester.view.viewInsets = const FakeViewPadding(bottom: 320);
          }
          await frames(25);
          expect(tester.takeException(), isNull);
          if (_openBenchmark) {
            // A saved edit re-emits the loaded page without changing its size.
            final newest =
                await (db.select(db.messages)
                      ..where((t) => t.conversationId.equals(active))
                      ..orderBy([(t) => OrderingTerm.desc(t.id)])
                      ..limit(1))
                    .getSingle();
            final sameBuilds = <String, int>{};
            final oldNoopHook = widgets.debugOnRebuildDirtyWidget;
            widgets.debugOnRebuildDirtyWidget = (element, _) {
              final name = element.widget.runtimeType.toString();
              sameBuilds.update(name, (n) => n + 1, ifAbsent: () => 1);
            };
            var sameMaxUs = 0;
            try {
              await (db.update(db.messages)
                    ..where((t) => t.id.equals(newest.id)))
                  .write(MessagesCompanion(content: Value(newest.content)));
              for (var n = 0; n < 20; n++) {
                final clock = Stopwatch();
                tester.binding.scheduleFrameCallback((_) => clock.start());
                tester.binding.addPostFrameCallback((_) {
                  if (clock.elapsedMicroseconds > sameMaxUs) {
                    sameMaxUs = clock.elapsedMicroseconds;
                  }
                });
                await tester.pump(const Duration(milliseconds: 16));
              }
            } finally {
              widgets.debugOnRebuildDirtyWidget = oldNoopHook;
            }
            debugPrint(
              'OPEN_NOOP hermes=$hermes messages=$messageCount frame_us=$sameMaxUs builds=${sameBuilds.values.fold(0, (a, b) => a + b)} widgets=$sameBuilds',
            );
            if (_assertQuiet) {
              expect(
                sameBuilds[hermes ? '_HermesMessageBubble' : 'MessageBubble'] ??
                    0,
                0,
                reason: 'identical saved data must not rebuild message bodies',
              );
            }
            final beforeSearch = SearchMessageTextCache.computations;
            final beforeEnvelope = HermesMessageHistory.envelopeComputations;
            final builds = <String, int>{};
            final old = widgets.debugOnRebuildDirtyWidget;
            widgets.debugOnRebuildDirtyWidget = (element, _) {
              final name = element.widget.runtimeType.toString();
              builds.update(name, (n) => n + 1, ifAbsent: () => 1);
            };
            var maxUs = 0;
            try {
              await (db.update(
                db.messages,
              )..where((t) => t.id.equals(newest.id))).write(
                MessagesCompanion(
                  content: Value('${newest.content}\nSaved edit'),
                ),
              );
              for (var n = 0; n < 20; n++) {
                final clock = Stopwatch();
                tester.binding.scheduleFrameCallback((_) => clock.start());
                tester.binding.addPostFrameCallback((_) {
                  if (clock.elapsedMicroseconds > maxUs) {
                    maxUs = clock.elapsedMicroseconds;
                  }
                });
                await tester.pump(const Duration(milliseconds: 16));
              }
            } finally {
              widgets.debugOnRebuildDirtyWidget = old;
            }
            debugPrint(
              'OPEN_PERF hermes=$hermes messages=$messageCount first_count=$firstCount search_on_open=$searchOnOpen envelope_on_open=$envelopeOnOpen search_on_edit=${SearchMessageTextCache.computations - beforeSearch} envelope_on_edit=${HermesMessageHistory.envelopeComputations - beforeEnvelope} open_us=$openUs followup_frame_us=$maxUs builds=${builds.values.fold(0, (a, b) => a + b)} widgets=$builds',
            );
            expect(openUs, greaterThan(0));
            if (_assertQuiet) {
              expect(
                builds[hermes ? '_HermesMessageBubble' : 'MessageBubble'] ?? 0,
                lessThanOrEqualTo(1),
                reason: 'one saved edit must rebuild only one message',
              );
              expect(
                searchOnOpen,
                0,
                reason: 'closed find must not project the page',
              );
              expect(
                envelopeOnOpen,
                lessThan(30),
                reason: 'only visible envelopes before first frame',
              );
              expect(
                HermesMessageHistory.envelopeComputations - beforeEnvelope,
                lessThanOrEqualTo(1),
                reason: 'an edit projects only its changed envelope',
              );
            }
            if (hermes && messageCount == 600 && _assertQuiet) {
              final history = tester.widget<HermesMessageHistory>(
                find.byType(HermesMessageHistory),
              );
              expect(history.messages.length, 200);
              final pagingBuilds = <String, int>{};
              final old = widgets.debugOnRebuildDirtyWidget;
              widgets.debugOnRebuildDirtyWidget = (element, _) {
                final name = element.widget.runtimeType.toString();
                pagingBuilds.update(name, (n) => n + 1, ifAbsent: () => 1);
              };
              try {
                history.onLoadOlder!();
                await frames(25);
              } finally {
                widgets.debugOnRebuildDirtyWidget = old;
              }
              expect(
                tester
                    .widget<HermesMessageHistory>(
                      find.byType(HermesMessageHistory),
                    )
                    .messages
                    .length,
                400,
              );
              expect(
                pagingBuilds['_HermesMessageBubble'] ?? 0,
                0,
                reason:
                    'an older page must not rebuild unchanged visible messages',
              );
            }
            navigator.pop();
            await frames(25);
            SearchMessageTextCache.computations = 0;
            HermesMessageHistory.envelopeComputations = 0;
            openUs = 0;
            openClock.reset();
            unawaited(
              navigator.push(
                MaterialPageRoute<void>(
                  settings: RouteSettings(name: '/chat/$active'),
                  builder: (_) => ChatScreen(conversationId: active),
                ),
              ),
            );
            await frames(25);
            debugPrint(
              'OPEN_REOPEN hermes=$hermes messages=$messageCount open_us=$openUs search_computations=${SearchMessageTextCache.computations} envelope_computations=${HermesMessageHistory.envelopeComputations}',
            );
            if (_assertQuiet) {
              expect(SearchMessageTextCache.computations, 0);
              expect(
                HermesMessageHistory.envelopeComputations,
                0,
                reason:
                    'reopening the same revision reuses partition-owned projections',
              );
            }
            return;
          }
          final violations = <String>[];
          if (_assertQuiet &&
              hermes &&
              container.exists(paginatedMessagesProvider(active))) {
            violations.add('hermes_started_native_paginator');
          }
          final input = find.byType(EditableText).last;
          expect(input, findsOneWidget);
          var draft = '';
          final rebuilds = <String, int>{};
          final oldHook = widgets.debugOnRebuildDirtyWidget;
          widgets.debugOnRebuildDirtyWidget = (element, builtOnce) {
            final name = element.widget.runtimeType.toString();
            rebuilds.update(name, (n) => n + 1, ifAbsent: () => 1);
          };
          addTearDown(() => widgets.debugOnRebuildDirtyWidget = oldHook);
          for (final event in [
            'sync_batch',
            'attachment_cycle',
            if (hermes) ...[
              'hermes_other_status',
              'hermes_catchup',
              'hermes_catchup_end',
            ],
            'hermes_status',
            'hermes_transient',
          ]) {
            // Sixteen keystrokes span about two seconds, then a background event.
            for (var key = 0; key < 16; key++) {
              draft += 'a';
              await tester.enterText(input, draft);
              await tester.pump(const Duration(milliseconds: 120));
            }
            queries.clear();
            rebuilds.clear();
            updates.counts.clear();
            final timer = Stopwatch()..start();
            switch (event) {
              case 'sync_batch':
                // Pull applies each row independently; do not hide invalidations
                // in an artificial transaction that production does not have.
                for (var i = 0; i < 20; i++) {
                  await db
                      .into(db.messages)
                      .insert(
                        MessagesCompanion.insert(
                          conversationId: background[i],
                          role: MessageRole.assistant,
                          status: MessageStatus.sent,
                          content: 'Background reply $i\n$_body',
                          createdAt: Value(
                            DateTime.utc(2026, 1, 2).add(Duration(seconds: i)),
                          ),
                        ),
                      );
                }
              case 'attachment_cycle':
                final reads = attachment!.blobs.reads;
                await tester.runAsync(() async {
                  final result = await attachment.service.syncAttachments(
                    allowUploads: false,
                  );
                  expect(result.degraded, isTrue);
                });
                expect(attachment.blobs.reads, reads);
              case 'hermes_other_status':
                await (db.update(
                  db.hermesGatewayAccounts,
                )..where((t) => t.gatewayId.equals('unrelated-gateway'))).write(
                  const HermesGatewayAccountsCompanion(
                    availability: Value(HermesGatewayAvailability.unavailable),
                  ),
                );
              case 'hermes_catchup':
              case 'hermes_catchup_end':
                repository.setGatewayCatchingUp(
                  'typing-gateway',
                  catchingUp: event == 'hermes_catchup',
                );
              case 'hermes_status':
                await (db.update(
                  db.hermesGatewayAccounts,
                )..where((t) => t.gatewayId.equals('typing-gateway'))).write(
                  const HermesGatewayAccountsCompanion(
                    availability: Value(HermesGatewayAvailability.unavailable),
                  ),
                );
              case 'hermes_transient':
                statuses.accept(
                  HermesTransientStatusActive(
                    gatewayId: 'typing-gateway',
                    channelId: 'typing-channel',
                    kind: HermesTransientStatusKind.typing,
                    expiresAt: DateTime.now().add(const Duration(seconds: 10)),
                  ),
                );
            }
            var frameMaxUs = 0;
            Future<void> eventFrame([Duration advance = Duration.zero]) async {
              final frame = Stopwatch();
              tester.binding.scheduleFrameCallback((_) => frame.start());
              tester.binding.addPostFrameCallback((_) {
                frame.stop();
                if (frame.elapsedMicroseconds > frameMaxUs) {
                  frameMaxUs = frame.elapsedMicroseconds;
                }
              });
              await tester.pump(advance);
            }

            await eventFrame();
            await eventFrame();
            if (const bool.fromEnvironment('LATE_STATUS_FRAMES') &&
                event.startsWith('hermes_')) {
              await eventFrame(const Duration(milliseconds: 450));
              await eventFrame(const Duration(milliseconds: 650));
            }
            if (event == 'attachment_cycle') {
              final reads = attachment!.blobs.reads;
              await tester.runAsync(() async {
                await attachment.service.syncAttachments(allowUploads: false);
              });
              await eventFrame();
              expect(
                attachment.blobs.reads,
                reads,
                reason: 'unchanged permanent errors must stay held',
              );
            }
            timer.stop();
            debugPrint(
              'TYPING_PERF hermes=$hermes event=$event wall_us=${timer.elapsedMicroseconds} query_us=${queries.micros} frame_max_us=$frameMaxUs queries=${queries.counts} providers=${updates.counts} widgets=$rebuilds',
            );
            if (_assertQuiet && event == 'sync_batch') {
              final reads = queries.counts['transcript'] ?? 0;
              if (reads > 2) violations.add('sync_batch_native_reads=$reads');
              for (final widget in ['_LocalChatScreen', '_HermesChatScreen']) {
                final builds = rebuilds[widget] ?? 0;
                if (builds != 0) violations.add('sync_batch_$widget=$builds');
              }
            }
            if (_assertQuiet && event == 'attachment_cycle' && !hermes) {
              final builds = rebuilds['MessageBubble'] ?? 0;
              if (builds != 0) {
                violations.add('attachment_bubble_builds=$builds');
              }
            }
            if (_assertQuiet && event == 'hermes_other_status') {
              final builds = rebuilds['_HermesChatScreen'] ?? 0;
              if (builds != 0) violations.add('unrelated_gateway_chat=$builds');
            }
            if (_assertQuiet &&
                hermes &&
                (event == 'hermes_transient' ||
                    event == 'hermes_status' ||
                    event == 'hermes_catchup' ||
                    event == 'hermes_catchup_end')) {
              for (final widget in [
                'HermesMessageHistory',
                '_HermesChatScreen',
                '_HermesMessageBubble',
                'HermesRichMessageContent',
                'UiAwareMarkdown',
              ]) {
                final builds = rebuilds[widget] ?? 0;
                if (builds != 0) {
                  violations.add('hermes_transient_$widget=$builds');
                }
              }
            }
            if (hermes &&
                (event == 'hermes_catchup' || event == 'hermes_catchup_end')) {
              expect(
                tester
                    .widget<HermesCatchUpIndicator>(
                      find.byType(HermesCatchUpIndicator),
                    )
                    .catchingUp,
                event == 'hermes_catchup',
              );
            }
            expect(tester.takeException(), isNull);
          }
          final timer = Stopwatch()..start();
          tester.view.resetViewInsets();
          navigator.pop();
          await tester.pump(const Duration(milliseconds: 16));
          timer.stop();
          final fresh = Stopwatch()..start();
          var freshFrames = 1;
          while (find
                  .textContaining('Background reply 19')
                  .evaluate()
                  .isEmpty &&
              freshFrames < 40) {
            await tester.pump(const Duration(milliseconds: 16));
            freshFrames++;
          }
          fresh.stop();
          debugPrint(
            'TYPING_RETURN hermes=$hermes wall_us=${timer.elapsedMicroseconds} fresh_frames=$freshFrames fresh_us=${fresh.elapsedMicroseconds} target_mounted=${find.text('Representative saved chat 19').evaluate().isNotEmpty} preview_found=${find.textContaining('Background reply 19').evaluate().isNotEmpty}',
          );
          expect(find.textContaining('Background reply 19'), findsOneWidget);
          if (_assertQuiet && freshFrames > 2) {
            violations.add('return_fresh_frames=$freshFrames');
          }
          await frames(25);
          expect(find.byType(ConversationsListScreen), findsOneWidget);
          expect(violations, isEmpty);
        } finally {
          await tester.pumpWidget(const SizedBox());
          container.dispose();
          containerDisposed = true;
          await statuses.dispose();
          for (var frame = 0; frame < 40; frame++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
        }
      });
    }
  }
}
