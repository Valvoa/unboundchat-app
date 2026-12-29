// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart' hide AttachmentType;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/folders/data/repositories/folder_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/main.dart' show initializeStartupLocalDataIdentity;
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart';
import 'package:unboundchat/services/subscription/downgrade_handler.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/silent_error_log_capture.dart';

/// The app built from the open copy with `config/example.json`: no Supabase,
/// one model server of the user's own. Everything between the composer and the
/// socket is the production graph.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory home;
  late SilentErrorLogCapture logs;

  setUp(() {
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    home = Directory.systemTemp.createTempSync('local_chat_no_backend_');
    final paths = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(home.path);
    const deviceLock = MethodChannel('plugins.flutter.io/local_auth');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      deviceLock,
      (call) async =>
          call.method == 'isDeviceSupported' ? true : const <String>[],
    );
    logs = SilentErrorLogCapture()..install();
    addTearDown(() {
      logs.clear();
      messenger.setMockMethodCallHandler(deviceLock, null);
      AppDirectories.clearCache();
      PathProviderPlatform.instance = paths;
      BackendBuildProfile.debugSelectedOverride = null;
      home.deleteSync(recursive: true);
    });
  });

  /// Everything above the normal course of events, and every record that
  /// carries an error whatever its level.
  Iterable<String> problems() => logs.lines.where(
    (line) => RegExp(
      r'\] (WARNING|ERROR|FATAL)|errorRuntimeType=|errorType=',
    ).hasMatch(line),
  );

  ProviderContainer openApp() => ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      databaseProvider.overrideWith((ref) {
        final db = AppDatabase.forTesting(
          NativeDatabase(File('${home.path}/chat.sqlite')),
        );
        ref.onDispose(db.close);
        return db;
      }),
      // The host has no connectivity plugin.
      connectivityCheckProvider.overrideWithValue(
        () async => NetworkStatus.online,
      ),
      platformConnectivityStreamProvider.overrideWith(
        (_) => Stream.value(NetworkStatus.online),
      ),
      // As on a Linux desktop; the test host calls itself Android.
      taskReminderServiceProvider.overrideWithValue(
        AgentReminderService(
          channelName: () => 'Tasks',
          channelDescription: () => 'Tasks',
          platform: TargetPlatform.linux,
        ),
      ),
    ],
  );

  testWidgets(
    'a new chat is sent, answered and still there after a restart',
    (tester) => _live(tester, () async {
      final server = await _ModelServer.start();
      addTearDown(server.close);

      final app = openApp();
      var open = true;
      addTearDown(() {
        if (open) app.dispose();
      });
      await app
          .read(selfHostedEndpointsProvider.notifier)
          .addEndpoint(name: 'My server', baseUrl: server.baseUrl);
      final modelList = app.listen(modelsProvider, (_, _) {});
      await app.read(modelsNotifierProvider.notifier).fetchModels();
      await _until(
        () => modelList.read().any((model) => model.id.endsWith('local-model')),
        reason: 'The own server never appeared in the model list',
      );
      final model = modelList.read().singleWhere(
        (m) => m.id.endsWith('local-model'),
      );
      app.read(selectedModelKeyProvider.notifier).state = model.uniqueKey;

      late WidgetRef ref;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: app,
          child: Consumer(
            builder: (_, value, _) {
              ref = value;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      // The shell shows no chat before the lock settings are read.
      await _until(
        () => !app.read(isAppLockedProvider),
        reason: 'The app stayed locked without a lock',
      );
      final snackBars = <String>[];
      int? chatId;
      final sender = ChatSender(
        ref: ref,
        container: app,
        scroll: ChatScrollController(
          scrollTargetMessageId: null,
          onScrolledToTarget: () {},
        ),
        lifecycle: app.read(appLifecycleServiceProvider),
        filePicker: FilePickerService(),
        getConversationId: () => chatId,
        setConversationId: (id) => chatId = id,
        notifyConversationCreated: (_) {},
        attachStreamingObservers: () {},
        isMounted: () => true,
        showSnackBar:
            ({
              required String message,
              SnackBarKind kind = SnackBarKind.neutral,
              String? actionLabel,
              VoidCallback? onAction,
            }) => snackBars.add(message),
      );
      final timetable = File('${home.path}/timetable.txt')
        ..writeAsStringSync('Hourly from 6:00.');
      final accepted = await sender
          .sendText(AppLocalizationsEn(), 'When is the ferry?', [
            PickedAttachment(
              path: timetable.path,
              name: 'timetable.txt',
              size: timetable.lengthSync(),
              mimeType: 'text/plain',
              type: AttachmentType.document,
            ),
          ]);
      expect(accepted, isTrue, reason: 'snack bars: $snackBars');
      Future<List<Message>> history(ProviderContainer app) =>
          app.read(messageRepositoryProvider).getMessages(chatId!);
      await _until(
        () async => (await history(app)).any(
          (row) =>
              row.role == MessageRole.assistant &&
              row.status == MessageStatus.sent,
        ),
        reason: 'The answer never completed',
      );
      await _until(
        () async =>
            (await app
                    .read(conversationRepositoryProvider)
                    .getConversation(chatId!))
                ?.title ==
            'Ferry schedule',
        reason: 'The chat server did not name the conversation',
      );
      expect(server.titles.single['model'], 'local-model');
      expect(
        jsonEncode(server.titles.single['messages']),
        contains('When is the ferry?'),
      );
      expect(server.prompts.first, contains('When is the ferry?'));
      // The model opened the attached file with a tool and saw its text.
      expect(server.prompts.last, contains('Hourly from 6:00.'));
      final folder = await app
          .read(folderRepositoryProvider)
          .createFolder(name: 'Trips');
      await app
          .read(conversationRepositoryProvider)
          .updateFolder(chatId!, folder.id);
      await app
          .read(conversationRepositoryProvider)
          .updateTitle(chatId!, 'Ferry times');
      await tester.pumpWidget(const SizedBox.shrink());
      app.dispose();
      open = false;

      final restarted = openApp();
      addTearDown(restarted.dispose);
      expect((await history(restarted)).map((row) => row.content), [
        'When is the ferry?',
        'Every hour.',
      ]);
      final chats = restarted.read(conversationRepositoryProvider);
      final found = await chats.searchConversations('ferry');
      expect(found.map((chat) => (chat.id, chat.folderId)), [
        (chatId, folder.id),
      ]);
      final attachments = await restarted
          .read(attachmentRepositoryProvider)
          .getAttachmentsForConversation(chatId!);
      expect(attachments.map((file) => file.fileName), ['timetable.txt']);
      expect(problems(), isEmpty);
      await chats.deleteConversation(chatId!);
      expect(await chats.getAllConversations(), isEmpty);
      expect(await history(restarted), isEmpty);
      // Its files go in the background; let that end before the app closes.
      await (chats as ConversationRepositoryImpl).fileCleanupSettled;
      expect(
        logs.lines.where(
          (line) => line.contains(LogEvents.syncLocalOrphanCleanupDegraded.id),
        ),
        isEmpty,
      );
    }),
  );

  testWidgets(
    'every start-up job ends quietly, signed out and not configured',
    (tester) => _live(tester, () async {
      final app = openApp();
      addTearDown(app.dispose);

      expect(
        await initializeStartupLocalDataIdentity(
          app,
          allowPersistedFallback: false,
        ),
        const LocalDataIdentity.guest(),
      );
      expect(
        logs.lines.where(
          (line) => line.contains(LogEvents.storageLocalDataClientObserved.id),
        ),
        hasLength(1),
        reason: 'the start-up must meet the missing client',
      );
      await app.read(agentOrchestratorServiceProvider).reconcilePendingCosts();
      await app.read(agentRuntimeFacadeProvider).reconcileAtStartup();
      final subscription = await app
          .read(subscriptionSyncServiceProvider)
          .syncStatus();
      expect(subscription.isPro, isFalse);
      await app.read(downgradeHandlerProvider).auditCurrentEntitlement();
      expect(await app.read(userDevicesProvider.future), isEmpty);

      expect(app.read(syncAuthProvider).isAuthenticated, isFalse);
      expect(app.read(syncServiceProvider).currentStatus.state, isNotNull);
      expect(
        app.read(syncPresentationStatusProvider).value?.presentationReadiness,
        SyncPresentationReadiness.notConfigured,
      );
      expect(problems(), isEmpty);
    }),
  );

  testWidgets(
    'the model list asks for a key when there is none',
    (tester) => _live(tester, () async {
      final app = openApp();
      addTearDown(app.dispose);
      final catalog = app.listen(modelsNotifierProvider, (_, _) {});
      await app.read(modelsNotifierProvider.notifier).fetchModels();
      expect(catalog.read().failure, ModelCatalogFailure.missingApiKey);
      expect(problems(), isEmpty);
    }),
  );

  testWidgets(
    'the model list recovers by itself once the own server is back',
    (tester) => _live(tester, () async {
      final server = await _ModelServer.start()
        ..down = true;
      addTearDown(server.close);
      final app = openApp();
      addTearDown(app.dispose);
      await app
          .read(selfHostedEndpointsProvider.notifier)
          .addEndpoint(name: 'My server', baseUrl: server.baseUrl);
      final models = app.listen(modelsProvider, (_, _) {});
      await app.read(modelsNotifierProvider.notifier).fetchModels();
      expect(models.read(), isEmpty);
      server.down = false;
      await _until(
        () => models.read().any((model) => model.id.endsWith('local-model')),
        reason: 'The catalog never retried',
      );
    }),
  );
}

Future<void> _until(
  FutureOr<bool> Function() done, {
  required String reason,
}) async {
  for (var attempt = 0; attempt < 1000; attempt++) {
    if (await done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail(reason);
}

/// Real sockets and real time inside the widget test.
Future<void> _live(WidgetTester tester, Future<void> Function() body) => tester
    .runAsync(() => HttpOverrides.runWithHttpOverrides(body, _LoopbackHttp()));

class _LoopbackHttp extends HttpOverrides {}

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
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

/// A minimal OpenAI-compatible server on loopback.
class _ModelServer {
  _ModelServer._(this._server);

  static Future<_ModelServer> start() async {
    final server = _ModelServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._server.listen(server._answer);
    return server;
  }

  final HttpServer _server;
  final prompts = <String>[];
  final titles = <Map<String, dynamic>>[];
  bool down = false;

  String get baseUrl => 'http://127.0.0.1:${_server.port}';
  Future<void> close() => _server.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    final body = await utf8.decodeStream(request);
    final response = request.response;
    if (down) {
      response.statusCode = HttpStatus.serviceUnavailable;
    } else if (request.uri.path.endsWith('/models')) {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'object': 'list',
          'data': [
            {'id': 'local-model', 'object': 'model'},
          ],
        }),
      );
    } else if (request.uri.path.endsWith('/chat/completions')) {
      final naming = body.contains('Generate a very short, concise title');
      if (naming) {
        titles.add(jsonDecode(body) as Map<String, dynamic>);
      } else {
        prompts.add(body);
      }
      response.headers.contentType = ContentType('text', 'event-stream');
      final readsFile = !naming && !body.contains('"role":"tool"');
      for (final delta in [
        if (naming)
          {'content': 'ICON: chats\nHUE: teal\nTITLE: Ferry schedule'}
        else if (readsFile)
          {
            'tool_calls': [
              {
                'index': 0,
                'id': 'call_1',
                'type': 'function',
                'function': {
                  'name': 'read_file',
                  'arguments': '{"path":"/chat/attachments/timetable.txt"}',
                },
              },
            ],
          }
        else ...[
          {'content': 'Every '},
          {'content': 'hour.'},
        ],
      ]) {
        response.write(
          'data: ${jsonEncode({
            'id': 'local',
            'choices': [
              {'index': 0, 'delta': delta, 'finish_reason': null},
            ],
          })}\n\n',
        );
      }
      response.write(
        'data: ${jsonEncode({
          'id': 'local',
          'choices': [
            {'index': 0, 'delta': <String, Object?>{}, 'finish_reason': readsFile ? 'tool_calls' : 'stop'},
          ],
        })}\n\ndata: [DONE]\n\n',
      );
    } else {
      response.statusCode = HttpStatus.notFound;
    }
    await response.close();
  }
}
