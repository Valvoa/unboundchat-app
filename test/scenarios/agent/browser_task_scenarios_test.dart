// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:unboundchat/services/agent/browser/browser_upload_transport.dart';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';

import '../../helpers/browser_task_fixtures.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/public_copy.dart';
import '../../helpers/test_database.dart';

// Scripted model calls, real tool round/adapter/kernel, real sandboxed driver.
// No provider calls. Native tests and Android diagnostics remain separate proof.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final task in [
    'upload',
    'wiki-search',
    'autocomplete',
    'cookie-overlay',
    'uncertain-submit',
    'navigation-batch',
    'new-tab',
    'popup',
  ]) {
    test(
      'scripted model observes and verifies $task through real tools',
      () async {
        final env = Platform.environment;
        const inputs = [
          'UNBOUND_TEST_NODE',
          'UNBOUND_TEST_CHROMIUM',
          'UNBOUND_TEST_DRIVER',
          'UNBOUND_TEST_LAUNCHER',
        ];
        if (skipInPublicCopyWithout(inputs)) return;
        for (final key in inputs) {
          expect(
            env[key],
            isNotNull,
            reason: '$key is required; no silent skip',
          );
        }
        final support = await Directory(
          '.dart_tool/lane6-${DateTime.now().microsecondsSinceEpoch}',
        ).create(recursive: true);
        final previous = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(support.absolute.path);
        addTearDown(() async {
          PathProviderPlatform.instance = previous;
          await support.delete(recursive: true);
        });
        final requests = <Uri>[];
        final uploadedBytes = <List<int>>[];
        final uploadReceived = Completer<void>();
        final releaseUploadResponse = Completer<void>();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final serving = server.listen((request) async {
          if (request.uri.path == '/api/upload') {
            requests.add(request.uri);
            uploadedBytes.add(
              await request.fold<List<int>>(
                [],
                (bytes, chunk) => bytes..addAll(chunk),
              ),
            );
            uploadReceived.complete();
            await releaseUploadResponse.future;
            request.response.write('saved');
            await request.response.close();
            return;
          }
          requests.add(request.uri);
          var html =
              browserTaskFixtures[request.uri.path
                  .split('/')
                  .last
                  .replaceFirst('.html', '')];
          if (html == null) {
            request.response.statusCode = 404;
          } else {
            request.response.headers.contentType = ContentType.html;
            request.response.write(html);
          }
          await request.response.close();
        });
        final origin = 'http://127.0.0.1:${server.port}';
        BrowserUrlValidation policy(String raw) {
          final uri = Uri.tryParse(raw);
          if (uri?.origin != origin) {
            return const BrowserUrlValidation.blocked('blocked_url_host');
          }
          return BrowserUrlValidation.allowed(
            navigationUri: uri!,
            safeUri: uri,
          );
        }

        final engine = PlaywrightBrowserSessionEngine(
          paths: PlaywrightBrowserPaths(
            node: env['UNBOUND_TEST_NODE']!,
            driver: env['UNBOUND_TEST_DRIVER']!,
            namespaceLauncher: env['UNBOUND_TEST_LAUNCHER'],
            chromium: env['UNBOUND_TEST_CHROMIUM']!,
          ),
          persistentSignIn: () async => false,
          testUrlPolicy: policy,
        );
        final browser = AgentBrowserSessionService(
          engine: engine,
          testUrlPolicy: policy,
        );
        final db = createTestDatabase();
        addTearDown(() async {
          if (!releaseUploadResponse.isCompleted) {
            releaseUploadResponse.complete();
          }
          await browser.dispose();
          await engine.dispose();
          await serving.cancel();
          await server.close(force: true);
          await db.close();
        });
        final runs = AgentRunRepository(db);
        final permissions = AgentPermissionService(runs);
        final files = FakeWorkspaceFileStore();
        const uploadScope = WorkspaceScopeBinding(conversationId: 1);
        const uploadText = 'exact approved bytes: €';
        files.seed(uploadScope, '/chat/proof.txt', uploadText);
        final capabilities = [
          for (final name in browserV2ToolNames)
            AgentBrowserV2Capability(
              name,
              browser,
              runs,
              permissions,
              uploadFileReader: (call, path) => BrowserUploadFile.readWorkspace(
                store: files,
                scope: uploadScope,
                path: path,
                checkCurrent: call.throwIfCancelled,
              ),
            ),
        ];
        final kernel = AgentCapabilityKernel(
          capabilities,
          runRepository: runs,
          permissionService: permissions,
        );
        final run = await runs.createRun(
          query: 'Complete fixture $task',
          title: task,
        );
        for (final category in [
          AgentPermissionCategory.browserInspect,
          AgentPermissionCategory.browserInteract,
          AgentPermissionCategory.browserSubmit,
          AgentPermissionCategory.urlFetch,
          AgentPermissionCategory.workspaceContentRead,
        ]) {
          await permissions.allowOnceForRun(runId: run.id, category: category);
        }
        const model = UnifiedModel(
          id: 'scripted',
          name: 'Scripted',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        );
        final specs = await BrowserRuntimeToolFamily(() => files).tools(
          const ToolSurfaceRequest(
            kind: TurnKind.live,
            conversationId: 1,
            projectId: null,
            model: model,
            modelProfile: ModelCapabilityProfile(
              supportsTools: true,
              supportsServerWebSearch: false,
              supportsVision: false,
              replayKind: ProviderReplayKind.none,
              contextLength: 8000,
              cacheRoute: PromptCacheRoute.none,
            ),
            privateChat: false,
            memoryEnabled: false,
            userProfileEnabled: false,
            grantedSshTargets: [],
            mcpServers: [],
            connectorAccountsLinked: false,
            platform: TargetPlatform.linux,
          ),
          const HermesToolSchemaCatalog(),
        );
        expect(
          specs
              .where((spec) => spec.name.startsWith('browser_'))
              .every((spec) => spec.parallelClass == ToolParallelClass.barrier),
          true,
        );
        final surface = ToolSurface(
          tools: specs,
          serverTools: const [],
          aliases: const {},
        );
        final store = DriftSessionStore(db);
        final session = await store.createSession(kind: AgentSessionKind.child);
        final ledger = SkillReadLedger();
        final turn = RuntimeTurnScope(
          run: run,
          session: session,
          kind: TurnKind.live,
          model: const UnifiedModel(
            id: 'scripted',
            name: 'Scripted',
            provider: ApiProviderType.openRouter,
          ),
          workspace: const WorkspaceScopeBinding(conversationId: 1),
          token: AgentRunCancellationToken(runId: run.id, syncId: run.syncId!),
          surface: surface,
          skillLedger: ledger,
          skillViews: SkillReadSession(ledger),
          memoryApplier: MemoryBatchApplier(),
          trustedUrlFetchHosts: const {'127.0.0.1'},
          attended: true,
          skillActor: SkillActor.foregroundAgent,
          userRequestedSkillEdit: false,
          privateChat: false,
          projectId: null,
          settings: const AgentRuntimeSettings(),
        );
        final gateway = _Gateway(kernel, capabilities);
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _Registry(files),
          gateway: gateway,
          store: store,
          files: files,
        );
        final executor = ToolRoundExecutor(
          store: store,
          dispatcher: dispatcher,
        );
        final guard = ToolCallGuardrailController(hardStopEnabled: true);
        var sequence = 0;
        Future<String> modelCall(String name, Map<String, Object?> args) async {
          await executor.execute(
            turn: turn,
            rawCalls: [
              SessionToolCall(
                id: 'script-${++sequence}',
                name: name,
                argumentsJson: jsonEncode(args),
              ),
            ],
            interimText: '',
            policy: const TurnPolicy(maxIterations: 12),
            guard: guard,
            emit: (_) {},
          );
          final rows = await store.activeMessages(session.id);
          final result = rows.lastWhere((row) => row.role == SessionRole.tool);
          expect(
            result.display.outcome,
            SessionToolOutcome.ok,
            reason: result.content
                .whereType<SessionTextPart>()
                .map((part) => part.text)
                .join(),
          );
          return result.content
              .whereType<SessionTextPart>()
              .map((part) => part.text)
              .join();
        }

        Map data(String result) =>
            jsonDecode(
                  result.substring(
                    result.indexOf('{'),
                    result.lastIndexOf('}') + 1,
                  ),
                )
                as Map;

        String ref(String observed, String role, String name) {
          final match =
              RegExp(
                '$role "${RegExp.escape(name)}"[^\\n]*?\\[ref=([^\\]]+)\\]',
              ).firstMatch(
                (jsonDecode(
                          observed.substring(
                            observed.indexOf('{'),
                            observed.lastIndexOf('}') + 1,
                          ),
                        )
                        as Map)['text']
                    as String,
              );
          expect(match, isNotNull, reason: observed);
          return match!.group(1)!;
        }

        var observed = await modelCall('browser_navigate', {
          'url':
              '$origin/${task == 'navigation-batch'
                  ? 'wiki-search'
                  : task == 'popup'
                  ? 'new-tab'
                  : task}.html',
        });
        if (task == 'new-tab' || task == 'popup') {
          final before = data(
            await modelCall('browser_tabs', {'action': 'list'}),
          );
          final parentId = before['active_tab_id'];
          final parentRef = ref(
            observed,
            task == 'new-tab' ? 'link' : 'button',
            task == 'new-tab' ? 'Open child article' : 'Open popup',
          );
          final opened = data(
            await modelCall('browser_click', {'ref': parentRef}),
          );
          expect(opened['new_tab_ids'], hasLength(1));
          expect(
            opened['state_digest'],
            isNot(opened['pre_state_digest']),
            reason: 'A retained background tab changes browser state',
          );
          final childId = (opened['new_tab_ids'] as List).single;
          expect(opened['active_tab_id'], parentId);
          expect(
            await modelCall('browser_snapshot', {}),
            contains('Parent page'),
          );
          await modelCall('browser_tabs', {
            'action': 'switch',
            'tab_id': childId,
          });
          expect(
            await modelCall('browser_snapshot', {}),
            contains('Search articles'),
          );
          // An observed parent ref cannot acquire authority in the child.
          await executor.execute(
            turn: turn,
            rawCalls: [
              SessionToolCall(
                id: 'borrowed-parent',
                name: 'browser_click',
                argumentsJson: jsonEncode({'ref': parentRef}),
              ),
            ],
            interimText: '',
            policy: const TurnPolicy(maxIterations: 12),
            guard: guard,
            emit: (_) {},
          );
          final refused = (await store.activeMessages(
            session.id,
          )).lastWhere((row) => row.role == SessionRole.tool);
          expect(refused.display.outcome, SessionToolOutcome.error);
          expect(refused.text, contains('stale'));
          await modelCall('browser_tabs', {
            'action': 'close',
            'tab_id': parentId,
          });
          expect(
            await modelCall('browser_snapshot', {}),
            contains('Search articles'),
          );
          final sibling = data(
            await modelCall('browser_tabs', {
              'action': 'open',
              'url': '$origin/new-tab.html',
              'activate': false,
            }),
          );
          expect(sibling['tabs'], hasLength(2));
          await modelCall('browser_tabs', {
            'action': 'close',
            'tab_id': childId,
          });
          expect(
            await modelCall('browser_snapshot', {}),
            contains('Parent page'),
          );
          expect(
            requests.where((uri) => uri.path == '/wiki-search.html'),
            hasLength(1),
            reason: 'Retain the original popup document without replay',
          );
          return;
        }
        if (task == 'wiki-search' || task == 'navigation-batch') {
          await modelCall('browser_type', {
            'ref': ref(observed, 'textbox', 'Search articles'),
            'text': 'Ada Lovelace',
          });
          observed = await modelCall('browser_snapshot', {});
          if (task == 'navigation-batch') {
            final oldRef = ref(observed, 'button', 'Search');
            final staleBox = ref(observed, 'textbox', 'Search articles');
            // Identical calls are collapsed by normalizeToolCalls, so the
            // dependent call must differ to reach the batch fence.
            final invokedBefore = gateway.invoked.length;
            await executor.execute(
              turn: turn,
              rawCalls: [
                SessionToolCall(
                  id: 'navigate-first',
                  name: 'browser_click',
                  argumentsJson: jsonEncode({'ref': oldRef}),
                ),
                SessionToolCall(
                  id: 'dependent-second',
                  name: 'browser_type',
                  argumentsJson: jsonEncode({
                    'ref': staleBox,
                    'text': 'Grace Hopper',
                  }),
                ),
              ],
              interimText: '',
              policy: const TurnPolicy(maxIterations: 12),
              guard: guard,
              emit: (_) {},
            );
            final rows = await store.activeMessages(session.id);
            final skipped = rows.singleWhere(
              (row) => row.toolCallId == 'dependent-second',
            );
            expect(skipped.text.toLowerCase(), contains('skip'));
            expect(
              gateway.invoked.sublist(invokedBefore),
              ['agent_browser_click'],
              reason:
                  'A dependent call must not reach the kernel after navigation',
            );
            return;
          }
          await modelCall('browser_click', {
            'ref': ref(observed, 'button', 'Search'),
          });
          observed = await modelCall('browser_snapshot', {});
          expect(
            observed,
            contains('First published computer algorithm, 1843'),
          );
          expect(
            requests.where((uri) => uri.queryParameters['q'] == 'Ada Lovelace'),
            hasLength(1),
          );
        } else if (task == 'autocomplete') {
          await modelCall('browser_type', {
            'ref': ref(observed, 'combobox', 'Find city'),
            'text': 'Zag',
          });
          // Filling settles bounded DOM changes; the next model turn observes
          // the live suggestion instead of guessing an Enter or old target.
          observed = await modelCall('browser_snapshot', {});
          await modelCall('browser_click', {
            'ref': ref(observed, 'option', 'Zagreb, Croatia'),
          });
          observed = await modelCall('browser_snapshot', {});
          expect(observed, contains('Zagreb, Croatia'));
        } else if (task == 'upload') {
          final args = {
            'ref': ref(observed, 'textbox', 'Approved file'),
            'path': '/chat/proof.txt',
          };
          final pending = data(await modelCall('browser_upload', args));
          expect(pending['status'], 'pending_confirmation');
          expect(uploadedBytes, isEmpty);
          expect(requests.where((uri) => uri.path == '/api/upload'), isEmpty);
          final draftId = pending['draft_id'] as String;
          final token = pending['confirmation_token'] as String;
          await runs.confirmExternalActionDraft(
            runId: run.id,
            draftId: draftId,
            confirmationToken: token,
          );
          final assigned = data(
            await modelCall('browser_upload', {
              ...args,
              'draft_id': draftId,
              'confirmation_token': token,
            }),
          );
          expect(assigned['status'], 'assigned');
          // Assignment does not await the page's async change handler. Join
          // server receipt first, then independently verify the page consumes
          // its response. A loaded runner must not race a three-second POST.
          await uploadReceived.future.timeout(const Duration(seconds: 30));
          expect(uploadedBytes, hasLength(1));
          expect(uploadedBytes.single, utf8.encode(uploadText));
          releaseUploadResponse.complete();
          final ready = data(
            await modelCall('browser_wait', {
              'text': 'saved',
              'timeout_ms': 15000,
            }),
          );
          expect(ready['status'], 'ready', reason: jsonEncode(ready));
        } else if (task == 'uncertain-submit') {
          final pending = await modelCall('browser_click', {
            'ref': ref(observed, 'button', 'Submit once'),
          });
          expect(pending, contains('pending_confirmation'));
          expect(
            requests.where((uri) => uri.path == '/api/uncertain'),
            isEmpty,
            reason: 'The fixture must receive zero submits before approval',
          );
        } else {
          await modelCall('browser_click', {
            'ref': ref(observed, 'button', 'Reject optional cookies'),
          });
          observed = await modelCall('browser_snapshot', {});
          await modelCall('browser_click', {
            'ref': ref(observed, 'button', 'Read article'),
          });
        }
        final owned = browser.sessionsForRun(run.id).single;
        final actual = await engine.inspect(owned, maxTextChars: 12000);
        final state =
            jsonDecode(
                  RegExp(
                    r'\{"clicks":.*?\}',
                    dotAll: true,
                  ).firstMatch(actual.text)!.group(0)!,
                )
                as Map;
        if (task == 'upload') {
          expect(state['selections'], 1);
          expect(state['uploaded'], 'saved');
        }
        if (task == 'wiki-search') expect(state['article'], 'Ada Lovelace');
        if (task == 'autocomplete') {
          expect(state['choices'], 1);
          expect(state['earlyEnter'], 0);
        }
        if (task == 'cookie-overlay') {
          expect(state['clicks'], 1);
          expect(state['rejected'], true);
        }
        final transcript = await store.activeMessages(session.id);
        expect(
          transcript.where((row) => row.role == SessionRole.tool),
          hasLength(sequence),
        );
      },
      skip: !Platform.isLinux,
    );
  }
}

class _Registry extends Fake implements ToolRegistry {
  _Registry(this.files);
  final FakeWorkspaceFileStore files;
  @override
  ToolAdapter? adapter(String id) =>
      id == 'browser' ? BrowserToolAdapter('browser', () => files) : null;
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  _Gateway(this.kernel, this.capabilities);
  final invoked = <String>[];
  final AgentCapabilityKernel kernel;
  final List<AgentBrowserV2Capability> capabilities;
  @override
  AgentCapabilityDefinition? definition(String name) =>
      capabilities.where((cap) => cap.name == name).firstOrNull?.definition;
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    invoked.add(request.kernelName);
    final result = await kernel.execute(
      AgentCapabilityCall(
        run: request.turn.run,
        name: request.kernelName,
        arguments: Map<String, dynamic>.from(request.arguments),
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: request.turn.surface.kernelScope,
        ),
        trustedUrlFetchHosts: request.turn.trustedUrlFetchHosts,
        isCancelled: () => request.turn.token.isCancelled,
        cancellationSignal: request.turn.token.cancelled,
      ),
    );
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: result,
      purity: definition(request.kernelName)!.purity,
      dispatched: true,
    );
  }
}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}
