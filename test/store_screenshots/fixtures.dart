// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/web_search_settings_provider.dart';
import 'package:unboundchat/features/chat/domain/web_search_settings.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/adaptive_workspace_shell.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/subscription/data/providers/server_alert_providers.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../tool/store_screenshots/content.dart';
import '../../tool/store_screenshots/composition.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import '../helpers/fake_workspace_file_store.dart';
import '../helpers/fake_agent_runtime_facade.dart';
import '../helpers/history_import_fake.dart';
import '../helpers/test_data_builders.dart';
import '../helpers/test_provider_overrides.dart';

const storeScreenNames = [
  '01_agent_chat',
  '02_encrypted',
  '03_agents',
  '04_add_device',
  '05_devices',
  '06_models',
  '07_research',
  '08_files_voice',
];
final storeNow = DateTime.utc(2026, 11, 4, 9, 41);
const _gateway = '00000000-0000-4000-8000-000000000001';

/// Representative local snapshots, never a claim about live catalog inventory,
/// connector reachability, account state or a functioning pairing grant.
class StoreFixture {
  StoreFixture(
    this.content,
    this.db,
    this.overrides,
    this.conversation,
    this.devices,
  );
  final StoreContent content;
  final AppDatabase db;
  final List<Override> overrides;
  final Conversation conversation;
  final NotifierProvider<E2eDevicesController, E2eDevicesState> devices;

  static Future<StoreFixture> create(
    StoreContent c,
    int screen,
    StoreTarget target,
  ) async {
    final compact = target == StoreTarget.playPhone || target.isDesktop;
    final historyTurns = target == StoreTarget.playTablet10 ? 1 : 0;
    final gatewayNames = {
      _gateway: c.text('agentName'),
      if (screen == 1 || screen == 2) ...{
        '00000000-0000-4000-8000-000000000002': c.text('researchAgentName'),
        '00000000-0000-4000-8000-000000000003': c.text('writingAgentName'),
      },
    };
    final models = <UnifiedModel>[
      for (var i = 0; i < 252; i++)
        UnifiedModel(
          id: i < 12 ? c.rows('models')[i]['id'] as String : 'demo/model-$i',
          name: i < 12
              ? c.rows('models')[i]['name'] as String
              : '${c.text('modelVariant')} ${i + 1}',
          provider: ApiProviderType.openRouter,
          contextLength: 200000,
          supportsReasoning: i.isEven,
          supportsVision: i % 3 == 0,
          supportsTools: true,
          promptPricing: .000001,
          completionPricing: .000003,
        ),
    ];
    final setup = createTestOverrides(models: models);
    final db = setup.db;
    final repository = DriftHermesMessengerRepository(db, now: () => storeNow);
    final binding = await repository.bindChannel(
      gatewayId: _gateway,
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      channelId: 'representative-travel',
      displayName: c.text('chatTitle'),
    );
    await repository.applyTopologySnapshot(
      HermesTopologySnapshot(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        gateways: [
          HermesTopologyGateway(
            gatewayId: _gateway,
            channels: [
              HermesTopologyChannel(
                channelId: 'representative-travel',
                displayName: c.text('chatTitle'),
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    await (db.update(
      db.conversations,
    )..where((t) => t.id.equals(binding.conversationId))).write(
      ConversationsCompanion(
        title: Value(c.text('chatTitle')),
        updatedAt: Value(storeNow),
      ),
    );
    final chatTexts = [
      for (final turn in c.rows('chatHistory').take(historyTurns)) ...[
        turn['prompt'] as String,
        turn['answer'] as String,
      ],
      if (!compact) c.text('chatPrompt'),
      c.text('chatAnswer'),
    ];
    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: chatTexts.length,
      events: [
        for (var i = 0; i < chatTexts.length; i++)
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'representative-travel',
            eventId: 'demo-event-$i',
            relayMessageId: 'demo-message-$i',
            sequence: i + 1,
            direction: compact || i.isOdd
                ? HermesMessageDirection.inbound
                : HermesMessageDirection.outbound,
            text: chatTexts[i],
            createdAt: storeNow.subtract(
              Duration(minutes: chatTexts.length - i),
            ),
            metadata: compact || i.isOdd
                ? const HermesRichEventMetadata(
                    version: 2,
                    textFormat: HermesTextFormat.markdown,
                  )
                : null,
          ),
      ],
    );
    final richConversation = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(binding.conversationId))).getSingle();
    final native = screen == 6 || screen == 7;
    final conversation = native
        ? buildTestConversation(
            id: 42,
            title: c.text(screen == 6 ? 'researchTitle' : 'mediaTitle'),
            modelId: models.first.id,
            providerId: 'openRouter',
            updatedAt: storeNow,
          )
        : richConversation;
    final nativeStartsWithAssistant = screen == 6
        ? compact || target == StoreTarget.playTablet7
        : !compact;
    final nativeHistory = c
        .rows(screen == 6 ? 'researchHistory' : 'mediaHistory')
        .take(screen == 7 ? (compact ? 0 : historyTurns + 1) : historyTurns)
        .toList();
    // Whole representative turns fill taller viewports. Omit the first prompt
    // on media captures so an earlier bubble is never cut under the app bar.
    final nativeTexts = [
      for (var i = 0; i < nativeHistory.length; i++) ...[
        if (screen != 7 || i != 0) nativeHistory[i]['prompt'] as String,
        nativeHistory[i]['answer'] as String,
      ],
      if (screen == 7 || !nativeStartsWithAssistant)
        c.text(screen == 6 ? 'researchPrompt' : 'mediaPrompt'),
      if (screen != 7) c.text('researchAnswer'),
    ];
    final messages = [
      for (var i = 0; i < nativeTexts.length; i++)
        buildTestMessage(
          id: 101 + i,
          requestMetadata: screen == 7 && i == nativeTexts.length - 1
              ? '{"agentAttachmentOnly":true}'
              : null,
          conversationId: 42,
          role: i.isEven == nativeStartsWithAssistant
              ? MessageRole.assistant
              : MessageRole.user,
          content: nativeTexts[i],
          createdAt: storeNow.subtract(
            Duration(minutes: nativeTexts.length - i),
          ),
          modelId: i.isEven == nativeStartsWithAssistant
              ? models.first.id
              : null,
          webSearchUsed: screen == 6 && i == nativeTexts.length - 1,
        ),
    ];
    final citations = [
      for (var i = 0; i < c.rows('sources').length; i++)
        Citation(
          id: i + 1,
          messageId: 101 + nativeTexts.length - 1,
          url: c.rows('sources')[i]['url'] as String,
          title: c.rows('sources')[i]['title'] as String,
          snippet: c.rows('sources')[i]['snippet'] as String,
          citationIndex: i + 1,
          createdAt: storeNow,
        ),
    ];
    final mediaMessageId = 101 + nativeTexts.length - 1;
    final attachments = [
      Attachment(
        id: 1,
        messageId: mediaMessageId,
        filePath: File(
          'build/store_screenshots/fixtures/demo-image.png',
        ).absolute.path,
        fileName: c.text('imageName'),
        type: AttachmentType.image,
        fileSize: 12000,
        mimeType: 'image/png',
      ),
      Attachment(
        id: 2,
        messageId: mediaMessageId,
        filePath: 'representative.pdf',
        fileName: c.text('documentName'),
        type: AttachmentType.document,
        fileSize: 184320,
        mimeType: 'application/pdf',
      ),
      Attachment(
        id: 3,
        messageId: mediaMessageId,
        filePath: 'representative.m4a',
        fileName: c.text('voiceName'),
        type: AttachmentType.audio,
        fileSize: 96000,
        mimeType: 'audio/mp4',
      ),
    ];
    final topics = c.strings('topics');
    final conversations = [
      conversation,
      for (var i = 0; i < 25; i++)
        buildTestConversation(
          id: 100 + i,
          title: topics
              .where((title) => title != conversation.title)
              .toList()[i],
          isBookmarked: i < 3,
          updatedAt: storeNow.subtract(Duration(hours: i + 1)),
        ),
    ];
    final devices = NotifierProvider<E2eDevicesController, E2eDevicesState>(
      () => E2eDevicesController((ref) => _Devices(c)),
    );
    final overrides = <Override>[
      ...setup.overrides,
      webSearchSettingsProvider.overrideWith(_WebSettings.new),
      ...streamOverrides(
        conversations: conversations,
        conversationsWithoutFolder: conversations,
        settled: true,
        projects: [
          for (var i = 0; i < 2; i++)
            buildTestProject(
              id: i + 1,
              name: c.strings('projectNames')[i],
              createdAt: storeNow,
              updatedAt: storeNow,
            ),
        ],
        messageAttachments: {if (screen == 7) mediaMessageId: attachments},
        messageCitations: {if (screen == 6) messages.last.id: citations},
      ),
      ...workspaceOverrides(FakeWorkspaceFileStore(now: storeNow)),
      userDisplayNameProvider.overrideWithValue(
        AsyncData(c.text('accountName')),
      ),
      currentUserProvider.overrideWithValue(
        User(
          id: '00000000-0000-4000-8000-0000000000a1',
          appMetadata: const {},
          userMetadata: {'full_name': c.text('accountName')},
          aud: 'authenticated',
          createdAt: storeNow.toIso8601String(),
          email: c.text('accountEmail'),
        ),
      ),
      todayTasksCountProvider.overrideWith((ref, day) => Stream.value(2)),
      chatClockProvider.overrideWithValue(() => storeNow),
      selectedModelKeyProvider.overrideWithBuild(
        (ref, notifier) => models.first.uniqueKey,
      ),
      conversationProvider(
        conversation.id,
      ).overrideWithValue(AsyncData(conversation)),
      liveConversationProvider(
        conversation.id,
      ).overrideWithValue(AsyncData(conversation)),
      conversationSystemPromptProvider(
        conversation.id,
      ).overrideWithValue(const AsyncData(null)),
      if (native)
        paginatedMessagesProvider(42).overrideWith(() => _Pages(42, messages)),
      hermesMessengerRepositoryProvider.overrideWithValue(repository),
      hermesRichMessengerRepositoryProvider.overrideWithValue(repository),
      appLifecycleServiceProvider.overrideWithValue(_Lifecycle()),
      hermesE2eGatewaysProvider.overrideWith(
        (ref) async => {
          for (final id in gatewayNames.keys) id: <String, dynamic>{},
        },
      ),
      e2eUsableGatewayIdsProvider.overrideWithValue(gatewayNames.keys.toSet()),
      e2ePushRegistrationProvider.overrideWithValue(null),
      hermesAndroidFcmBridgeProvider.overrideWithValue(null),
      hermesRelaySessionProvider.overrideWith((ref) async => null),
      // Captures display saved messages; no live mailbox or interactive send
      // authority exists for the representative device/profile snapshots.
      hermesReadyInteractiveMessengerProvider.overrideWithValue(null),
      asyncOpenRouterServiceProvider.overrideWith((ref) async => null),
      agentRuntimeFacadeProvider.overrideWith((ref) {
        final runtime = FakeAgentRuntimeFacade();
        ref.onDispose(runtime.dispose);
        return runtime;
      }),
      conversationAgentProfileProvider.overrideWith(
        (ref, key) => Stream.value(AgentProfile.hermesDefaults),
      ),
      cachedAgentProfilesProvider.overrideWithValue({
        for (final id in gatewayNames.keys) id: AgentProfile.hermesDefaults,
      }),
      agentDisplayNamesProvider.overrideWithValue(gatewayNames),
      agentReachabilityProbeProvider.overrideWithValue((_) async {}),
      agentReachabilityProvider.overrideWith((ref, id) => Stream.value(true)),
      e2eProtocolStateFailureProvider.overrideWith(
        (ref, id) => Stream.value(null),
      ),
      hermesManagementAccessProvider.overrideWithValue(
        HermesManagementAccess.ready,
      ),
      hermesManagementRemoteRepositoryProvider.overrideWithValue(_Remote()),
      hermesManagementCacheRepositoryProvider.overrideWithValue(_Cache()),
      hermesManagementNowProvider.overrideWithValue(() => storeNow),
      hermesManagementRelayBaseUriProvider.overrideWithValue(
        Uri.parse('https://relay.example.test/api'),
      ),
      hermesHistoryImportPortProvider.overrideWithValue(FakeHistory()),
      hermesMigrationsProvider.overrideWith((ref) async => <String, String>{}),
      hermesModelAccessSummaryProvider.overrideWith(
        (ref, id) => const HermesModelAccessReady('OpenRouter'),
      ),
      byocEntryPinsProvider.overrideWithValue(
        ByocReleasePins(
          connectorVersion: '0.0.0',
          connectorSha256: '0' * 64,
          hermesCommit: '0' * 40,
        ),
      ),
      addCodeAvailabilityProvider.overrideWith((ref, binding) async => true),
      serverAlertsVisibleProvider.overrideWithValue(false),
      chatEngineCatalogProvider.overrideWithValue(
        AsyncData(
          ChatEngineCatalog(
            agents: [
              for (final entry in gatewayNames.entries)
                ChatAgentEngine(
                  engine: HermesEngine(gatewayId: entry.key),
                  label: entry.value,
                  availability: ConversationListAvailability.available,
                  canCreateDraft: true,
                ),
            ],
          ),
        ),
      ),
    ];
    // Replace the shared helper's intentionally empty count with demo counts.
    overrides.removeWhere(
      (entry) => entry.origin == projectConversationCountProvider,
    );
    overrides.add(
      projectConversationCountProvider.overrideWith(
        (ref, id) => Stream.value(id == 1 ? 4 : 6),
      ),
    );
    return StoreFixture(c, db, overrides, conversation, devices);
  }

  Widget screen(int index, {required bool desktop}) => switch (index) {
    0 || 6 || 7 => AdaptiveWorkspaceShell(
      location: Uri.parse('/chat/${conversation.id}'),
      child: AppCanvas(
        child: ChatScreen(
          conversationId: conversation.id,
          desktopEmbedded: desktop,
        ),
      ),
    ),
    1 => const HermesManagementScreen(initialGatewayId: _gateway),
    2 => const HermesManagementScreen(),
    3 => AddCodeScreen(
      screen: AddCodeFrame.a1,
      // This synthetic display code has no relay grant and cannot pair.
      deviceCode: 'K7F2-9QXD-M4PA-7RHT',
      remaining: const Duration(minutes: 5),
      onCopy: () {},
      onCancel: () {},
      onNewCode: () {},
    ),
    4 => E2eDevicesScreen(
      controllerProvider: devices,
      now: () => storeNow,
      onAddCode: () {},
    ),
    5 => const ModelSelectionScreen(includeAgents: true),
    _ => throw ArgumentError.value(index),
  };

  Future<void> dispose() async {
    await db.close();
  }
}

class _Pages extends PaginatedMessagesNotifier {
  _Pages(super.conversationId, this.messages);
  final List<Message> messages;
  @override
  PaginatedMessagesState build() =>
      PaginatedMessagesState(messages: messages, hasMoreMessages: false);
}

class _Cache implements HermesManagementCacheRepository {
  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(HermesCachedManagementTopology([]));
}

class _Remote implements HermesManagementRemoteRepository {
  @override
  HermesManagementRemoteOperation beginOperation() => _Operation();
}

class _Operation extends Mock implements HermesManagementRemoteOperation {
  @override
  Future<bool> synchronizeRuntime() async => true;
  @override
  void close() {}

  @override
  Future<HermesRemoteManagementTopology> refresh() async =>
      HermesRemoteManagementTopology([]);
}

class _Devices implements E2eDeviceActions, E2eTrustedDeviceActions {
  _Devices(this.content);
  final StoreContent content;
  @override
  Future<List<E2eDeviceRow>> load() async => [
    E2eDeviceRow(
      id: 'phone',
      fingerprint:
          '7f3a92c4d8e1b6500dacc731eb09f64297a3bc186efd52047a062eb1d395c8fa',
      current: true,
      name: content.text('phoneName'),
      platform: 'android',
      addedAt: DateTime.utc(2026, 10, 20),
    ),
    E2eDeviceRow(
      id: 'laptop',
      fingerprint:
          'b61e0d57c2a984f60e13a79bd405fc822d0987ef1bc36a54e920f6718dc3b5a0',
      current: false,
      name: content.text('laptopName'),
      platform: 'windows',
      addedAt: DateTime.utc(2026, 10, 22),
      lastSeenAt: storeNow,
    ),
    E2eDeviceRow(
      id: 'work-pc',
      fingerprint:
          '4c9ae213ad807b655e3c9a40bf217608d4e5a3910ce8b4fd63a279c0f548d1e7',
      current: false,
      name: content.text('workPcName'),
      platform: 'linux',
      addedAt: DateTime.utc(2026, 10, 25),
      lastSeenAt: storeNow.subtract(const Duration(hours: 2)),
    ),
  ];
  @override
  Future<E2eDeviceChange> revoke(String endpoint) async =>
      E2eDeviceChange.applied;
  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;
  @override
  Stream<void> get authorityChanges => const Stream.empty();
  @override
  Future<bool> closeOffer() async => true;
  @override
  Future<bool> cancellationPending() async => false;
}

class _Lifecycle extends Mock implements AppLifecycleService {
  int? _id;
  @override
  void setCurrentConversation(int? id) {
    _id = id;
  }

  @override
  bool isConversationOpen(int id) => _id == id;
  @override
  int? get currentOpenConversationId => _id;
}

class _WebSettings extends WebSearchSettingsNotifier {
  @override
  WebSearchSettings build() => const WebSearchSettings(showCitations: true);
}
