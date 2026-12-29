// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_profile_gate.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/mock_backup_scheduler.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/recording_partition_hooks.dart';
import '../../../helpers/reminder_tasks_repository.dart';
import '../../../helpers/service_failure_logs.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

const _guest = LocalDataIdentity.guest();
final _first = LocalDataIdentity.authenticated('first-account');
final _second = LocalDataIdentity.authenticated('second-account');
const _zdrKey = 'privacy_zdr_enabled';

/// The production partition controller, rebuild hooks, privacy settings and
/// runtime facade. Only storage, HTTP and platform edges are substituted.
class _Rig {
  _Rig({
    Map<String, Object> saved = const {},
    Map<LocalDataIdentity, Future<SharedPreferences>> preferences = const {},
  }) {
    SharedPreferences.setMockInitialValues(saved);
    final fixture = createTestOverrides(models: [testModelClaude35]);
    addTearDown(fixture.db.close);
    final files = Directory.systemTemp.createTempSync('account_switch_');
    addTearDown(() => files.deleteSync(recursive: true));
    final storage = MockSecureStorageService();
    when(
      () => storage.localDataIdentity,
    ).thenAnswer((_) => container.read(localDataIdentityProvider));
    // Each account has its own secrets, as in the real store.
    final secrets = <(LocalDataIdentity, Object?), String>{};
    (LocalDataIdentity, Object?) slot(Invocation call) =>
        (storage.localDataIdentity, call.positionalArguments.first);
    when(
      () => storage.read(any()),
    ).thenAnswer((call) async => secrets[slot(call)]);
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      secrets[slot(call)] = call.positionalArguments.last as String;
    });
    when(() => storage.delete(any())).thenAnswer((call) async {
      secrets.remove(slot(call));
    });
    when(() => storage.getApiKey(any())).thenAnswer((_) async => 'test-key');
    final backup = MockBackupService();
    // The rebuild reads the disk after it retires the old account's settings.
    // Live screens rebuild their model list meanwhile, before the gate opens.
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      await container.pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      duringRebuild?.call();
    });
    when(backup.protectCommittedMediaRestore).thenAnswer((_) async {});
    final scheduler = MockBackupScheduler();
    when(scheduler.rebindActiveIdentity).thenAnswer((_) async {
      if (failRebuild) throw StateError('synthetic rebuild failure');
    });
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    final sync = MockSyncService();
    when(sync.beginLocalDataPartitionSwitch).thenAnswer((_) async {});
    when(sync.dispose).thenReturn(null);
    when(() => provider.isFreeTier).thenReturn(false);
    when(_stream).thenAnswer((call) {
      requests.add((
        container.read(localDataIdentityProvider),
        call.namedArguments[#zdrEnabled] as bool,
      ));
      return Stream.value(
        const StreamingChunk(content: 'Done', finishReason: 'stop'),
      );
    });
    final replaced = {
      databaseProvider,
      secureStorageProvider,
      modelsProvider,
      syncServiceProvider,
      syncQueueManagerProvider,
    };
    container = ProviderContainer(
      overrides: [
        ...fixture.overrides.where((o) => !replaced.contains(o.origin)),
        databaseProvider.overrideWith((ref) {
          final db = AppDatabase.forTesting(
            NativeDatabase.memory(),
            localDataIdentity: ref.watch(localDataIdentityProvider),
          );
          ref.onDispose(() => unawaited(db.close()));
          return db;
        }),
        secureStorageProvider.overrideWithValue(storage),
        syncServiceProvider.overrideWithValue(sync),
        backupServiceProvider.overrideWithValue(backup),
        settingsBackupSchedulerProvider.overrideWithValue(scheduler),
        tasksRepositoryProvider.overrideWithValue(ReminderTasksRepository()),
        workspaceFileStoreProvider.overrideWith(
          (ref) async => DriftWorkspaceFileStore(
            ref.watch(databaseProvider),
            WorkspaceStoragePaths(files),
            legacyProjects: LegacyProjectMountBackend(
              ref.watch(projectRepositoryProvider),
            ),
          ),
        ),
        agentBrowserProfileGateProvider.overrideWithValue(
          AgentBrowserProfileGate(erase: () async {}),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          MemoryIdentityPersistence()..value = _guest,
        ),
        localDataPartitionHooksProvider.overrideWith(
          (ref) => RecordingPartitionHooks(
            ref,
            delegate: RiverpodLocalDataPartitionHooks(ref),
          ),
        ),
        for (final MapEntry(key: identity, value: source)
            in preferences.entries)
          localDataSharedPreferencesProvider(
            identity,
          ).overrideWith((ref) => source),
        asyncOpenRouterServiceProvider.overrideWith((ref) async => provider),
        aiTransferConsentApplePlatformProvider.overrideWithValue(false),
        isAppLockedProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    // An open chat keeps the model list, and through it this setting, alive.
    addTearDown(container.listen(modelsProvider, (_, _) {}).close);
  }

  late final ProviderContainer container;
  final provider = MockOpenRouterService();

  /// Every model request: the account it left from and its retention flag.
  final requests = <(LocalDataIdentity, bool)>[];
  void Function()? duringRebuild;
  bool failRebuild = false;

  Stream<StreamingChunk> _stream() => provider.streamMessage(
    modelId: any(named: 'modelId'),
    messages: any(named: 'messages'),
    transferPurpose: any(named: 'transferPurpose'),
    transferOperation: any(named: 'transferOperation'),
    requestIsCurrent: any(named: 'requestIsCurrent'),
    freeTierPurpose: any(named: 'freeTierPurpose'),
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
    serverTools: any(named: 'serverTools'),
    onServerToolActivity: any(named: 'onServerToolActivity'),
    promptCache: any(named: 'promptCache'),
    captureProviderReplay: any(named: 'captureProviderReplay'),
    cancelToken: any(named: 'cancelToken'),
  );

  /// The cutover behind every sign-in, sign-out and account change.
  Future<bool> become(LocalDataIdentity identity) =>
      activateAuthLocalDataIdentity(
        container.read,
        identity.userId,
        isCurrent: () => true,
      );

  PrivacySettingsNotifier get settings =>
      container.read(privacySettingsProvider.notifier);

  /// Sends one message. A started turn is followed to its own end, so its
  /// model request has happened by the time this returns.
  Future<RuntimeSendResult> send() async {
    final identity = container.read(localDataIdentityProvider);
    final chat = await container
        .read(conversationRepositoryProvider)
        .createConversation(title: 'First chat');
    final facade = container.read(agentRuntimeFacadeProvider);
    final settled = facade
        .watchTurn(chat.id)
        .firstWhere((turn) => !turn.active && turn.lastStopReason != null);
    settled.ignore();
    final result = await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: 'Hello',
        model: testModelClaude35,
        identity: identity,
      ),
    );
    if (result.status == RuntimeSendStatus.started) await settled;
    await facade.stop(chat.id);
    return result;
  }
}

Matcher _event(String name, [String fields = '']) =>
    contains(allOf(contains('event=$name'), contains(fields)));

Matcher _refusal(PrivacyPolicyUnavailableReason reason) => throwsA(
  isA<PrivacyPolicyUnavailableException>().having(
    (error) => error.reason,
    'reason',
    reason,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a message goes out after sign-in without a restart', () async {
    final logs = captureServiceFailureLogs();
    final rig = _Rig();
    await rig.settings.waitForLoad();
    logs.clear();

    expect(await rig.become(_first), isTrue);
    final sent = await rig.send();

    expect(sent.status, RuntimeSendStatus.started, reason: logs.join('\n'));
    expect(rig.requests, [(_first, false)]);
    expect(logs, _event('ui.privacy_settings.observed', 'source=load'));
    expect(logs, isNot(_event('ui.privacy_setting.blocked')));
    expect(logs, isNot(_event('agent.orchestrator_run.blocked')));
  });

  test('nothing is authorized before the new account opens', () async {
    final rig = _Rig();
    await rig.settings.waitForLoad();
    Object? refusal;
    PrivacySettings? shown;
    bool? listNarrowed;
    rig.duringRebuild = () {
      shown = rig.container.read(privacySettingsProvider);
      listNarrowed = rig.container.read(zdrEnabledProvider);
      unawaited(
        rig.settings.waitForLoad().then<void>(
          (_) {},
          onError: (Object error) => refusal = error,
        ),
      );
    };

    expect(await rig.become(_first), isTrue);

    expect(shown!.resolution, PrivacyPolicyResolution.unresolved);
    expect(listNarrowed, isTrue);
    expect(refusal, isA<PrivacyPolicyUnavailableException>());
    expect((await rig.settings.waitForLoad()).identity, _first);
  });

  test('each account keeps its own retention choice across switches', () async {
    final rig = _Rig(saved: {localDataPreferenceKey(_first, _zdrKey): true});
    final guest = await rig.settings.waitForLoad();
    expect(guest.zdrEnabled, isFalse);

    final choices = [
      (_first, true),
      (_second, false),
      (_first, true),
      (_guest, false),
    ];
    for (final (identity, zdr) in choices) {
      final before = await rig.settings.waitForLoad();
      expect(await rig.become(identity), isTrue);
      expect(before.isCurrent, isFalse);
      final after = await rig.settings.waitForLoad();
      expect(after.identity, identity);
      expect(after.zdrEnabled, zdr);
      expect(after.isCurrent, isTrue);
      expect(rig.container.read(zdrEnabledProvider), zdr);
      expect((await rig.send()).status, RuntimeSendStatus.started);
    }
    expect(rig.requests, choices);
  });

  test('a switch during a held load never uses the departed account', () async {
    final held = Completer<SharedPreferences>();
    final rig = _Rig(
      saved: {localDataPreferenceKey(_second, _zdrKey): true},
      preferences: {_first: held.future},
    );
    await rig.settings.waitForLoad();
    expect(await rig.become(_first), isTrue);
    final waiting = expectLater(
      rig.settings.waitForLoad(),
      _refusal(PrivacyPolicyUnavailableReason.contextChanged),
    );

    expect(await rig.become(_second), isTrue);
    await waiting;
    held.complete(await SharedPreferences.getInstance());
    await rig.container.pump();

    final current = await rig.settings.waitForLoad();
    expect(current.identity, _second);
    expect(current.zdrEnabled, isTrue);
    expect(rig.container.read(privacySettingsProvider).zdrEnabled, isTrue);
    expect((await rig.send()).status, RuntimeSendStatus.started);
    expect(rig.requests, [(_second, true)]);
  });

  test('two sign-ins in a row settle on the last account', () async {
    final rig = _Rig(saved: {localDataPreferenceKey(_second, _zdrKey): true});
    await rig.settings.waitForLoad();

    final first = rig.become(_first);
    final second = rig.become(_second);
    await first;
    expect(await second, isTrue);

    final current = await rig.settings.waitForLoad();
    expect(current.identity, _second);
    expect(current.zdrEnabled, isTrue);
    expect((await rig.send()).status, RuntimeSendStatus.started);
    expect(rig.requests, [(_second, true)]);
  });

  test('a failed switch keeps sending closed and leaves no wait', () async {
    final logs = captureServiceFailureLogs();
    final rig = _Rig(saved: {localDataPreferenceKey(_first, _zdrKey): true});
    await rig.settings.waitForLoad();
    logs.clear();
    int ended() => logs
        .where((line) => line.contains('event=ui.privacy_setting.blocked'))
        .length;
    Future<void> expectClosed() => expectLater(
      rig.settings.waitForLoad(),
      _refusal(PrivacyPolicyUnavailableReason.contextChanged),
    );

    rig.failRebuild = true;
    expect(await rig.become(_first), isFalse);
    await expectClosed();
    final endedBeforeRetry = ended();

    rig.failRebuild = false;
    int? endedWhileClosed;
    Future<void>? closed;
    rig.duringRebuild = () {
      endedWhileClosed = ended();
      closed = expectClosed();
    };
    final controller = localDataPartitionControllerProvider.notifier;
    expect(await rig.container.read(controller).retryFailedOperation(), isTrue);
    await closed;

    expect(endedWhileClosed, endedBeforeRetry + 1);
    expect(rig.requests, isEmpty);
    expect((await rig.send()).status, RuntimeSendStatus.started);
    expect(rig.requests, [(_first, true)]);
  });

  test('unreadable settings after sign-in still refuse the message', () async {
    final logs = captureServiceFailureLogs();
    // A saved choice of the wrong type cannot be read as a yes or a no.
    final rig = _Rig(
      saved: {localDataPreferenceKey(_first, _zdrKey): 'unreadable'},
    );
    await rig.settings.waitForLoad();
    logs.clear();

    expect(await rig.become(_first), isTrue);
    final sent = await rig.send();

    expect(sent.status, RuntimeSendStatus.blockedConsent);
    expect(sent.admissionFailure, AiTransferAdmissionFailure.contextChanged);
    expect(rig.requests, isEmpty);
    expect(
      rig.container.read(privacySettingsProvider).failure,
      PrivacyPolicyUnavailableReason.loadFailed,
    );
    expect(rig.container.read(zdrEnabledProvider), isTrue);
    expect(logs, _event('ui.privacy_setting.blocked', 'reason=load_failed'));
    expect(
      logs,
      _event('agent.orchestrator_run.blocked', 'phase=privacy_admission'),
    );
  });
}
