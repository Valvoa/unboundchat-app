// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'dart:convert';
import 'package:flutter/services.dart' show PlatformException, MethodChannel;
import 'package:unboundchat/services/agent/browser/android_browser_action_channel.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/browser_tool_schemas.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:image/image.dart' as image;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/browser/browser_page_extras.dart';

import '../../../../helpers/test_database.dart';
import 'package:unboundchat/services/agent/browser/browser_upload_transport.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';

// Keep service/capability mapping real; only opening a WebView is replaced.
class _UnusedNativeController extends Fake implements InAppWebViewController {}

class _NativeReceiptEngine extends _Engine {
  _NativeReceiptEngine(this.nativeEngine);
  final InAppWebViewBrowserSessionEngine nativeEngine;
  @override
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
  }) => nativeEngine.snapshot(
    session,
    sinceRev: sinceRev,
    scopeRef: scopeRef,
    interactiveOnly: interactiveOnly,
    maxChars: maxChars,
    offset: offset,
  );
  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) => nativeEngine.act(session, request);
  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) => nativeEngine.classifyEffect(session, ref, action, key: key);
  @override
  Future<void> closeSession(String id) => nativeEngine.closeSession(id);
}

class _Engine extends Fake
    implements
        BrowserSessionEngine,
        BrowserAxSessionEngine,
        BrowserContinuationSnapshotEngine,
        BrowserExtrasSessionEngine,
        BrowserActionAvailabilityEngine,
        BrowserActionUnavailableReasonEngine {
  late BrowserSession session;
  late BrowserAxSnapshot page;
  late BrowserEffectClassification effect;
  bool? actionsAvailable;
  bool extractionIncomplete = false;
  @override
  bool? pageActionsAvailable(String sessionId) => actionsAvailable;
  String? unavailableReason;
  BrowserAxSnapshot? replacementPage;
  BrowserActionRequest? lastRequest;
  @override
  String? pageActionsUnavailableReason(String sessionId) =>
      unavailableReason ??
      (actionsAvailable == false
          ? 'browser_actions_require_webview_update'
          : null);
  int actions = 0;
  BrowserActionCode? enterCode;
  BrowserActionCode? actionCode;
  bool timeoutNavigation = false;
  bool takeoverOnSnapshot = false;
  bool dialogPending = false;
  final redirectRoutes = <String, String>{};
  final navigationHops = <String>[];
  Object? closeFailure;
  Object? snapshotFailure;
  Completer<void>? closeGate;
  final closes = <String>[];

  Map<String, Object?>? lastContinuation;
  @override
  Future<BrowserAxSnapshot> continuationSnapshot(
    BrowserSession session, {
    required Map<String, Object?> continuation,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
  }) async {
    lastContinuation = continuation;
    return page;
  }

  @override
  Future<Map<String, Object?>> pendingDialog(BrowserSession session) async => {
    'pending': true,
    'type': 'confirm',
    'dialog_id': 'd1',
    'doc': page.doc,
  };

  @override
  Future<bool> answerDialog(
    BrowserSession session, {
    required bool accept,
    String? promptText,
  }) => throw StateError('inspection must not answer the dialog');

  @override
  Future<Map<String, Object?>> waitFor(
    BrowserSession session, {
    String? text,
    String? goneRef,
    String? urlContains,
    int timeoutMs = 5000,
  }) async => {'ok': false, 'code': 'TIMEOUT'};

  @override
  Future<List<Map<String, Object?>>> getImages(BrowserSession session) async =>
      [
        {
          'src': 'https://example.com/shoe.png',
          'alt': 'Shoe',
          'width': 50,
          'height': 20,
          'visible': true,
        },
      ];

  @override
  Future<Map<String, Object?>> console(
    BrowserSession session, {
    bool clear = false,
  }) async => {
    'console_messages': [
      {'type': 'log', 'text': 'ready'},
    ],
    'js_errors': const [],
    'total_messages': 1,
    'total_errors': 0,
  };

  @override
  Future<List<BrowserAnnotationBox>> annotations(
    BrowserSession session,
  ) async => [const BrowserAnnotationBox('e1', 10, 10, 30, 20)];

  @override
  Future<BrowserImageBytes?> screenshotBytes(
    BrowserSession session, {
    int maxWidth = 1280,
  }) async {
    final bitmap = image.Image(width: 412, height: 915);
    image.fill(bitmap, color: image.ColorRgb8(255, 255, 255));
    return BrowserImageBytes(
      bytes: Uint8List.fromList(image.encodeJpg(bitmap)),
      mimeType: 'image/jpeg',
      viewport: page.viewport,
    );
  }

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    if (timeoutNavigation) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.timedOut,
        errorType: 'timeout',
        timedOut: true,
      );
    }
    var finalUrl = url;
    navigationHops.add(finalUrl.toString());
    for (var hop = 0; hop < 3; hop++) {
      final location = redirectRoutes[finalUrl.toString()];
      if (location == null) break;
      finalUrl = finalUrl.resolve(location);
      navigationHops.add(finalUrl.toString());
    }
    session = BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: finalUrl,
    );
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
  }) async {
    if (snapshotFailure case final error?) throw error;
    if (dialogPending) throw const BrowserSessionException.dialogPending();
    if (takeoverOnSnapshot) {
      takeoverOnSnapshot = false;
      throw BrowserTakeoverResumedException(session.id);
    }
    if (!interactiveOnly && scopeRef == null) return page;
    final byRef = {for (final node in page.nodes) node.ref: node};
    bool inScope(BrowserAxNode node) {
      for (var current = node, i = 0; i < 100; i++) {
        if (current.ref == scopeRef) return true;
        final parent = byRef[current.parent];
        if (parent == null) break;
        current = parent;
      }
      return false;
    }

    final scoped = page.nodes.where(
      (node) => scopeRef == null || inScope(node),
    );
    final retained = scoped
        .where((node) => !interactiveOnly || node.actionable)
        .toList();
    final retainedRefs = retained.map((node) => node.ref).toSet();
    String? retainedParent(BrowserAxNode node) {
      var parent = node.parent;
      for (var i = 0; parent != null && i < 100; i++) {
        if (retainedRefs.contains(parent)) return parent;
        parent = byRef[parent]?.parent;
      }
      return null;
    }

    int retainedDepth(BrowserAxNode node) {
      var depth = 0;
      var parent = retainedParent(node);
      while (parent != null && depth < 100) {
        depth++;
        parent = retainedParent(byRef[parent]!);
      }
      return depth;
    }

    final nodes = [
      for (final node in retained)
        BrowserAxNode(
          ref: node.ref,
          role: node.role,
          name: node.name,
          depth: retainedDepth(node),
          parent: retainedParent(node),
          view: node.view,
          hit: node.hit,
          coveredBy: node.coveredBy,
          hint: node.hint,
          value: node.value,
          sensitive: node.sensitive,
          actionable: node.actionable,
          disabled: node.disabled,
          level: node.level,
          checked: node.checked,
        ),
    ];
    return BrowserAxSnapshot(
      sessionId: page.sessionId,
      doc: page.doc,
      rev: page.rev,
      url: page.url,
      title: page.title,
      viewport: page.viewport,
      nodes: nodes,
      frames: page.frames
          .where((frame) => nodes.any((node) => node.ref == frame.ref))
          .toList(),
      scrollRoots: page.scrollRoots
          .where((ref) => scoped.any((node) => node.ref == ref))
          .toList(),
      text: nodes.map((node) => node.name).join('\n'),
      truncated: false,
      offset: offset,
    );
  }

  @override
  Future<Map<String, Object?>> extract(
    BrowserSession session, {
    String? scopeRef,
    int maxChars = 20000,
  }) async => {
    'url': page.url.toString(),
    'text': page.text,
    'truncated': page.truncated,
    'incomplete': extractionIncomplete,
  };

  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => effect;

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    actions++;
    lastRequest = request;
    if (replacementPage != null) page = replacementPage!;
    return BrowserActionOutcome(
      code: request.action == 'press'
          ? enterCode ?? BrowserActionCode.ok
          : actionCode ?? BrowserActionCode.ok,
      beforeRev: 1,
      afterRev: 2,
      url: session.currentUrl!,
      navigated: false,
      changedRefs: const [],
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closes.add(sessionId);
    await closeGate?.future;
    final error = closeFailure;
    if (error != null) throw error;
  }
}

// Models Android's process-wide exclusive cookie/WebView admission.
class _ExclusiveEngine extends _Engine {
  String? activeSession;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    if (activeSession != null && activeSession != sessionId) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_session_busy',
      );
    }
    final result = await super.openUrl(
      sessionId: sessionId,
      runId: runId,
      url: url,
    );
    if (result.isSuccess) {
      activeSession = sessionId;
      page = _page(sessionId);
    }
    return result;
  }

  @override
  Future<void> closeSession(String sessionId) async {
    await super.closeSession(sessionId);
    if (activeSession == sessionId) activeSession = null;
  }
}

class _TabEffectEngine extends _Engine implements BrowserTabsSessionEngine {
  bool unsupported = false;
  String selectedTab = 'parent';
  @override
  Map<String, Object?> tabMetadata(String sessionId) => {
    'active_tab_id': selectedTab,
    'tab_count': actions == 0 || unsupported ? 1 : 2,
    'new_tab_ids': actions == 0 || unsupported ? <String>[] : ['child'],
    if (actions > 0 && unsupported) 'popup_limit': 'popup_unsupported',
  };
}

class _UploadEngine extends _Engine implements BrowserUploadSessionEngine {
  Map<String, Object?> target = {
    'tab': 'parent',
    'origin': 'https://example.com',
    'signature': 'file-input',
    'backend_node': 42,
    'accept': '.txt',
    'multiple': false,
  };
  String? limit;
  bool timeout = false;
  int assignments = 0;
  @override
  String? uploadLimit(String sessionId) => limit;
  @override
  Future<Map<String, Object?>> inspectUpload(
    BrowserSession session, {
    required String doc,
    required String ref,
  }) async => {...target, 'doc': doc, 'ref': ref};
  @override
  Future<Map<String, Object?>> assignUpload(
    BrowserSession session, {
    required BrowserUploadPermit permit,
  }) async {
    final target = permit.target;
    final current = await inspectUpload(
      session,
      doc: page.doc,
      ref: target['ref'] as String,
    );
    if (jsonEncode(target) != jsonEncode(current)) {
      return {'code': 'UPLOAD_CHANGED'};
    }
    assignments++;
    return timeout
        ? {'code': 'TIMEOUT', 'unknown': true}
        : {'code': 'OK', 'assigned': true};
  }
}

class _ActionReceiptEngine extends _Engine implements BrowserTabsSessionEngine {
  @override
  Map<String, Object?> tabMetadata(String sessionId) => {
    'active_tab_id': 'parent',
    'tab_count': actions == 0 ? 1 : 2,
    'new_tab_ids': <String>[],
  };

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async => BrowserTabActionOutcome(await super.act(session, request), {
    'new_tab_ids': ['child'],
  });
}

class _DialogIdentityEngine extends _Engine {
  int answers = 0;
  @override
  Future<Map<String, Object?>> pendingDialog(BrowserSession session) async => {
    'pending': true,
    'type': 'confirm',
    'tab_id': 'tab',
    'page_id': page.doc,
    'dialog_id': 'dialog',
  };
  @override
  Future<bool> answerDialog(
    BrowserSession session, {
    required bool accept,
    String? promptText,
  }) async {
    answers++;
    return true;
  }
}

class _ActionToolEngine extends _Engine
    implements BrowserCoordinateTargetEngine {
  (double, double)? coordinates;
  @override
  Future<Map<String, Object?>> coordinateTarget(
    BrowserSession session, {
    required String doc,
    required double x,
    required double y,
  }) async {
    coordinates = (x, y);
    return {'code': 'OK', 'ref': 'e1'};
  }
}

class _RealKernelInvoker implements KernelInvoker {
  _RealKernelInvoker(this.kernel, this.run);
  final AgentCapabilityKernel kernel;
  final AgentRun run;
  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    final result = await kernel.execute(
      AgentCapabilityCall(
        run: run,
        name: name,
        arguments: args,
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
      ),
    );
    return KernelInvocationResult(
      kernelName: name,
      result: result,
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: !result.hasError,
    );
  }
}

class _StructuredEngine extends _Engine
    implements BrowserStructuredReadSessionEngine {
  final reads = <(String, Map<String, Object?>)>[];
  @override
  Future<Map<String, Object?>> readPage(
    BrowserSession session, {
    required String operation,
    required Map<String, Object?> arguments,
  }) async {
    reads.add((operation, arguments));
    return {
      'doc': page.doc,
      'text': 'Next bounded chunk',
      'truncated': true,
      'continuation': 'bound-next-token',
      'limits': {'max_chars': 2000},
      'rows': [
        {'id': 'row2', 'name': 'Observed item'},
      ],
    };
  }
}

class _SchemaTurn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _SchemaTurn(this.run);
  @override
  final AgentRun run;
}

class _SchemaState extends Fake implements ToolAdapterState {
  _SchemaState(this.runId, this.sessionId);
  final int runId;
  final String sessionId;
  final values = <String, Object?>{};
  @override
  Future<void> write(String key, Object? value) async {
    values[key] = value;
  }

  @override
  Object? read(String key) => values.containsKey(key)
      ? values[key]
      : key == 'runId'
      ? runId
      : key == 'sessionId'
      ? sessionId
      : null;
}

class _SchemaInvoker extends Fake implements KernelInvoker {}

Object? _schemaSample(Map schema) {
  if (schema['enum'] is List) return (schema['enum'] as List).first;
  return switch (schema['type']) {
    'string' => 'e1',
    'integer' || 'number' => schema['minimum'] ?? 1,
    'boolean' => true,
    'array' => [_schemaSample(schema['items'] as Map)],
    'object' => <String, Object?>{},
    _ => throw StateError('unhandled schema type'),
  };
}

BrowserAxSnapshot _page(
  String sessionId, {
  String? sensitive,
  Uri? url,
  String? heading,
  String title = 'Checkout',
  String? value,
  String text = '- button "Pay now" [ref=e1]',
}) => BrowserAxSnapshot(
  sessionId: sessionId,
  doc: 'a' * 32,
  rev: 1,
  url: url ?? Uri.parse('https://example.com/checkout'),
  title: title,
  viewport: const BrowserAxViewport(
    width: 412,
    height: 915,
    dpr: 2,
    scrollX: 0,
    scrollY: 0,
    scrollHeight: 1200,
  ),
  nodes: [
    if (heading != null)
      BrowserAxNode(
        ref: 'h1',
        role: 'heading',
        name: heading,
        level: 1,
        depth: 0,
        view: 'visible',
        actionable: false,
      ),
    BrowserAxNode(
      ref: 'e1',
      role: sensitive == null ? 'button' : 'textbox',
      name: sensitive == null ? 'Pay now' : 'Password',
      depth: 0,
      view: 'visible',
      actionable: true,
      sensitive: sensitive,
      value: value,
    ),
  ],
  frames: const [],
  scrollRoots: const [],
  text: text,
  truncated: false,
  offset: 0,
);

// Lane 1/2 provide this bounded wire fact; refs alone cannot prove movement.
class _ScrollStatePage extends BrowserAxSnapshot {
  _ScrollStatePage(BrowserAxSnapshot page, this.top)
    : super(
        sessionId: page.sessionId,
        doc: page.doc,
        rev: page.rev,
        url: page.url,
        title: page.title,
        viewport: page.viewport,
        nodes: page.nodes,
        frames: page.frames,
        scrollRoots: page.scrollRoots,
        text: page.text,
        truncated: page.truncated,
        offset: page.offset,
      );
  final int top;
  @override
  Map<String, Object?> toToolJson() => {
    ...super.toToolJson(),
    'scroll_state': [
      {'ref': 'e1', 'scrollTop': top, 'maxY': 1000},
    ],
  };
}

class _TabStatePage extends _ScrollStatePage {
  _TabStatePage(BrowserAxSnapshot page, this.tab) : super(page, 0);
  final String tab;
  @override
  Map<String, Object?> toToolJson() => {...super.toToolJson(), 'tab_id': tab};
}

BrowserEffectClassification _effect({
  String risk = 'high',
  String effect = 'transmit',
}) => BrowserEffectClassification(
  effect: effect,
  risk: risk,
  method: 'post',
  host: 'example.com',
  name: 'Pay now',
  actionUrl: 'https://example.com/pay',
  enctype: 'application/x-www-form-urlencoded',
  fields: const [
    {'name': 'item', 'label': 'Item', 'value': 'shoes'},
  ],
  payloadFields: const [
    ['item', 'shoes'],
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('platform without coordinate input still requires a click ref', () {
    final narrowed = browserSchemaForFeatures({
      'type': 'function',
      'function': browserClickToolSchema,
    }, structuredReads: false);
    final parameters = (narrowed['function'] as Map)['parameters'] as Map;
    expect(parameters['properties'], isNot(contains('x')));
    expect(parameters['properties'], isNot(contains('y')));
    expect(parameters['required'], ['ref']);
  });

  late AppDatabase database;
  late AgentRunRepository repository;
  late AgentPermissionService permissions;
  late _Engine engine;
  late AgentBrowserSessionService service;
  late AgentRun run;
  late String sessionId;

  setUp(() async {
    database = createTestDatabase();
    repository = AgentRunRepository(database);
    permissions = AgentPermissionService(repository);
    engine = _Engine();
    service = AgentBrowserSessionService(engine: engine);
    run = await repository.createRun(query: 'shop', title: 'browser v2');
    final opened = await service.openUrl(
      runId: run.id,
      url: 'https://example.com/checkout',
    );
    sessionId = opened.sessionId;
    engine.page = _page(sessionId);
    engine.effect = _effect();
  });

  tearDown(() async {
    await service.dispose();
    await database.close();
  });

  AgentCapabilityCall call(String name, Map<String, dynamic> arguments) =>
      AgentCapabilityCall(
        run: run,
        name: name,
        arguments: arguments,
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
      );

  test(
    'real kernel private host refusal keeps its policy reason in saved steps and telemetry',
    () async {
      const url = 'http://127.0.0.1/PRIVATE_PATH_SENTINEL';
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final capability = AgentBrowserV2Capability(
        'agent_browser_open',
        service,
        repository,
        permissions,
      );
      final permission = permissions.check(
        run: run,
        capability: capability.definition,
        arguments: {'url': url},
      );
      await permissions.requestConfirmation(
        run: run,
        capability: capability.definition,
        category: permission.category,
        scope: permission.scope,
      );
      await permissions.allowOnceForRun(
        runId: run.id,
        category: permission.category,
        scope: permission.scope,
      );
      final kernel = AgentCapabilityKernel(
        [capability],
        runRepository: repository,
        permissionService: permissions,
      );
      final result = await kernel.execute(
        call('agent_browser_open', {'url': url}),
      );
      expect(result.data['error_type'], 'blocked_url_host');
      expect(result.data['failure_category'], 'permission_denied');
      expect(result.faultCode, 'agent_browser_host_blocked_or_unresolved');
      expect(result.faultStage, 'permission');
      expect(result.policyDenied, isTrue);
      final steps = await repository.getSteps(run.id);
      final saved = jsonDecode(steps.last.outputJson!);
      expect(saved['errorType'], 'blocked_url_host');
      expect(saved['errorCode'], 'agent_browser_host_blocked_or_unresolved');
      final log = lines.join('\n');
      expect(log, contains('event=agent.capability_execution.blocked'));
      expect(log, contains('origin=kernel_result_blocked_url_host'));
      expect(
        log,
        contains('errorCode=agent_browser_host_blocked_or_unresolved'),
      );
      expect(log, isNot(contains('agent_browser_failure_unclassified')));
      expect(log, isNot(contains('PRIVATE_PATH_SENTINEL')));
      expect(jsonEncode(saved), isNot(contains('PRIVATE_PATH_SENTINEL')));
      expect(
        const BrowserSessionException(
          status: BrowserNavigationStatus.blocked,
          errorType: 'blocked_url_host',
        ).errorCode,
        'agent_browser_host_blocked_or_unresolved',
      );
    },
  );

  for (final code in [
    'browser_native_boundary_unavailable',
    'browser_native_session_missing',
    'browser_native_invalid_request',
    'browser_native_document_changed',
    'browser_native_action_unknown',
    'browser_native_queue_full',
    'browser_native_reply_invalid',
  ]) {
    test(
      'real kernel open classifies $code and gives an honest recovery hint',
      () async {
        engine.snapshotFailure = BrowserNativeException(
          PlatformException(
            code: code,
            message: 'https://private.test/secret',
            details: 'private page content',
          ),
        );
        final lines = <String>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          lines.add(
            'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
          );
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final capability = AgentBrowserV2Capability(
          'agent_browser_open',
          service,
          repository,
          permissions,
        );
        final permission = permissions.check(
          run: run,
          capability: capability.definition,
          arguments: {'url': 'https://example.com/'},
        );
        await permissions.requestConfirmation(
          run: run,
          capability: capability.definition,
          category: permission.category,
          scope: permission.scope,
        );
        await permissions.allowOnceForRun(
          runId: run.id,
          category: permission.category,
          scope: permission.scope,
        );
        final kernel = AgentCapabilityKernel(
          [capability],
          runRepository: repository,
          permissionService: permissions,
        );
        final result = await kernel.execute(
          call('agent_browser_open', {'url': 'https://example.com/'}),
        );
        expect(result.hasError, isTrue);
        expect(result.data['error_code'], code);
        expect(result.data['recovery_hint'], isNotEmpty);
        expect(result.faultCode, code);
        expect(
          result.unknownEffect,
          const {
            'browser_native_document_changed',
            'browser_native_action_unknown',
            'browser_native_reply_invalid',
          }.contains(code),
        );
        expect(lines.join('\n'), contains('errorCode=$code'));
        expect(lines.join('\n'), isNot(contains('tool_failure_unclassified')));
        expect(jsonEncode(result.data), isNot(contains('private')));
        expect(lines.join('\n'), isNot(contains('private')));
      },
    );
  }

  test(
    'close then failed initial snapshot releases admission for another open',
    () async {
      await service.closeSession(sessionId);
      await service.dispose();
      final exclusive = _ExclusiveEngine();
      engine = exclusive;
      service = AgentBrowserSessionService(engine: engine);
      final lines = <String>[];
      AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
        lines.add(
          'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
        );
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      final capability = AgentBrowserV2Capability(
        'agent_browser_open',
        service,
        repository,
        permissions,
      );
      exclusive.snapshotFailure = BrowserNativeException(
        PlatformException(code: 'browser_native_action_unknown'),
      );
      final failed = await capability.execute(
        call('agent_browser_open', {'url': 'https://example.com/'}),
      );
      expect(failed.hasError, isTrue);
      expect(failed.data['new_session_closed'], isTrue);
      expect(failed.data['recovery_hint'], contains('Open the URL again'));
      expect(exclusive.activeSession, isNull);
      expect(exclusive.closes, hasLength(1));
      expect(lines.join('\n'), contains('stage=initial_snapshot'));
      expect(
        lines.join('\n'),
        contains('errorCode=browser_native_action_unknown'),
      );
      exclusive.snapshotFailure = null;
      final opened = await capability.execute(
        call('agent_browser_open', {'url': 'https://example.com/'}),
      );
      expect(opened.hasError, isFalse);
      expect(opened.data['session_id'], exclusive.activeSession);
    },
  );

  test(
    'failed initial snapshot keeps a caller-owned session available',
    () async {
      engine.snapshotFailure = BrowserNativeException(
        PlatformException(code: 'browser_native_reply_invalid'),
      );
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_open',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_open', {
              'url': 'https://example.com/',
              'session_id': sessionId,
            }),
          );
      expect(result.data['error_code'], 'browser_native_reply_invalid');
      expect(engine.closes, isEmpty);
      expect(service.session(runId: run.id, sessionId: sessionId), isNotNull);
    },
  );

  test(
    'initial snapshot cleanup failure preserves cause and recoverable debt',
    () async {
      await service.closeSession(sessionId);
      await service.dispose();
      engine = _ExclusiveEngine();
      service = AgentBrowserSessionService(engine: engine);
      engine.snapshotFailure = BrowserNativeException(
        PlatformException(code: 'browser_native_action_unknown'),
      );
      engine.closeFailure = StateError('private native cleanup detail');
      final lines = <String>[];
      AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
        lines.add(
          'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
        );
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      final capability = AgentBrowserV2Capability(
        'agent_browser_open',
        service,
        repository,
        permissions,
      );
      try {
        final failed = await capability.execute(
          call('agent_browser_open', {'url': 'https://example.com/'}),
        );
        expect(failed.data['error_code'], 'browser_native_action_unknown');
        expect(failed.data['new_session_closed'], isFalse);
        expect(
          failed.data['recovery_hint'],
          contains('cleanup was not confirmed'),
        );
        expect(
          service.ownsCloseSession(runId: run.id, sessionId: engine.session.id),
          isTrue,
        );
        expect(lines.join('\n'), contains('stage=initial_snapshot_cleanup'));
        expect(
          lines.join('\n'),
          contains('event=agent.browser_session_cleanup.degraded'),
        );
        expect(lines.join('\n'), isNot(contains('private')));
      } finally {
        engine.closeFailure = null;
        engine.snapshotFailure = null;
      }
      expect(
        (await capability.execute(
          call('agent_browser_open', {'url': 'https://example.com/'}),
        )).hasError,
        isFalse,
      );
    },
  );

  test('initial snapshot user handback retains its original session', () async {
    engine.takeoverOnSnapshot = true;
    final result = await AgentBrowserV2Capability(
      'agent_browser_open',
      service,
      repository,
      permissions,
    ).execute(call('agent_browser_open', {'url': 'https://example.com/'}));
    expect(result.hasError, isFalse);
    expect(result.data['status'], 'user_took_over');
    expect(engine.closes, isEmpty);
  });

  test(
    'phone parse failures name fixed fields and hide exception data',
    () async {
      for (final (failure, field) in [
        (
          const FormatException('Invalid browser ref', 'private page text'),
          'result.nodes.ref',
        ),
        (
          const FormatException('private exception text', 'private source'),
          'result',
        ),
      ]) {
        engine.snapshotFailure = failure;
        final result = await AgentBrowserV2Capability(
          'agent_browser_snapshot',
          service,
          repository,
          permissions,
        ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
        expect(result.data['error_type'], 'browser_invalid_payload');
        expect(result.data['problems'], [
          '$field: could not parse browser payload; take a fresh snapshot',
        ]);
        expect(jsonEncode(result.data), isNot(contains('private')));
      }
    },
  );

  test('phone malformed scope gets a safe field repair hint', () async {
    final result =
        await AgentBrowserV2Capability(
          'agent_browser_snapshot',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_snapshot', {
            'session_id': sessionId,
            'scope_ref': 'private-digest-value',
          }),
        );
    expect(result.data['error_type'], 'browser_invalid_payload');
    expect(result.data['problems'], [
      'scope_ref: must be a ref from the latest snapshot (e.g. "e12")',
    ]);
    expect(jsonEncode(result.data), isNot(contains('private-digest-value')));
  });

  test(
    'phone direct structured read drops optional blanks before engine',
    () async {
      await service.dispose();
      final structured = _StructuredEngine();
      service = AgentBrowserSessionService(engine: structured);
      final opened = await service.openUrl(
        runId: run.id,
        url: 'https://example.com/',
      );
      structured.page = _page(opened.sessionId);
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_find',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_find', {
              'session_id': opened.sessionId,
              'role': 'textbox',
              'name': '',
              'scope_ref': '',
            }),
          );
      expect(result.hasError, false, reason: result.error);
      expect(structured.reads.single.$1, 'find');
      expect(structured.reads.single.$2, {'role': 'textbox'});
    },
  );

  test('phone empty approval tokens do not approve submission', () async {
    await permissions.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );

    final result =
        await AgentBrowserV2Capability(
          'agent_browser_type',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_type', {
            'session_id': sessionId,
            'ref': 'e1',
            'text': 'Test',
            'submit': true,
            'draft_id': '',
            'confirmation_token': '',
          }),
        );
    // Typing is local; the separate Enter that submits must still wait.
    expect(engine.actions, 1);
    expect(engine.lastRequest?.action, 'type');
    expect(result.data['status'], 'pending_confirmation');
    expect(result.data['error_type'], isNot('browser_invalid_request'));
  });

  for (final changed in [
    'none',
    'bytes',
    'field',
    'origin',
    'tab',
    'session',
    'ref',
    'document',
    'file-id',
    'file-name',
    'mime',
    'size',
    'late-bytes',
    'timeout',
  ]) {
    test('upload approval binds exact $changed facts and is one use', () async {
      for (final category in [
        AgentPermissionCategory.browserInteract,
        AgentPermissionCategory.workspaceContentRead,
        AgentPermissionCategory.browserSubmit,
      ]) {
        await permissions.allowOnceForRun(runId: run.id, category: category);
      }
      await service.dispose();
      final upload = _UploadEngine()..timeout = changed == 'timeout';
      engine = upload;
      var source = BrowserUploadFile(
        id: 'file-1',
        name: 'proof.txt',
        mime: 'text/plain',
        bytes: Uint8List.fromList([97, 98, 99]),
      );
      var reads = 0;
      service = AgentBrowserSessionService(
        engine: upload,
        uploadFileReader: (call, path) async {
          reads++;
          if (changed == 'late-bytes' && reads == 3) {
            return BrowserUploadFile(
              id: source.id,
              name: source.name,
              mime: source.mime,
              bytes: Uint8List.fromList([100, 101, 102]),
            );
          }
          return source;
        },
      );
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/upload',
      )).sessionId;
      upload.page = _page(sessionId);
      final approvedSource = source;
      final approvedTarget = Map<String, Object?>.of(upload.target);
      final capability = AgentBrowserV2Capability(
        'agent_browser_upload',
        service,
        repository,
        permissions,
      );
      final kernel = AgentCapabilityKernel(
        [capability],
        runRepository: repository,
        permissionService: permissions,
      );
      final args = <String, Object?>{
        'session_id': sessionId,
        'ref': 'e1',
        'path': '/chat/proof.txt',
      };
      final pending = await kernel.execute(call('agent_browser_upload', args));
      expect(pending.data['status'], 'pending_confirmation');
      expect(upload.assignments, 0);
      final draftId = pending.data['draft_id'] as String;
      final token = pending.data['confirmation_token'] as String;
      // Model/page-written confirmation tokens alone have no authority.
      final early = await kernel.execute(
        call('agent_browser_upload', {
          ...args,
          'draft_id': draftId,
          'confirmation_token': token,
        }),
      );
      expect(early.hasError, true);
      expect(upload.assignments, 0);
      reads = 1;
      final draft = (await repository.listExternalActionDrafts(
        runId: run.id,
      )).single;
      expect(draft.targetSummary, contains('proof.txt'));
      expect(draft.targetSummary, contains('https://example.com'));
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: draftId,
        confirmationToken: token,
      );
      if (changed == 'bytes') {
        source = BrowserUploadFile(
          id: source.id,
          name: source.name,
          mime: source.mime,
          bytes: Uint8List.fromList([100, 101, 102]),
        );
      } else if (['file-id', 'file-name', 'mime', 'size'].contains(changed)) {
        source = BrowserUploadFile(
          id: changed == 'file-id' ? 'other-file' : source.id,
          name: changed == 'file-name' ? 'different.txt' : source.name,
          mime: changed == 'mime' ? 'application/octet-stream' : source.mime,
          bytes: changed == 'size'
              ? Uint8List.fromList([97, 98, 99, 100])
              : source.bytes,
        );
      } else if (changed == 'field') {
        upload.target['backend_node'] = 43;
      } else if (changed == 'origin') {
        upload.target['origin'] = 'https://other.example.com';
      } else if (changed == 'tab') {
        upload.target['tab'] = 'other-tab';
      } else if (changed == 'document') {
        upload.target['document'] = 'replacement';
      } else if (changed == 'session') {
        args['session_id'] = 'missing-owned-session';
      } else if (changed == 'ref') {
        args['ref'] = 'e2';
      }
      final approved = {
        ...args,
        'draft_id': draftId,
        'confirmation_token': token,
      };
      final result = await kernel.execute(
        call('agent_browser_upload', approved),
      );
      expect(result.hasError, changed != 'none', reason: result.error);
      expect(upload.assignments, ['none', 'timeout'].contains(changed) ? 1 : 0);
      if (changed == 'timeout') {
        expect(result.data['error_type'], 'outcome_unknown');
        expect(result.data['timed_out'], true);
        expect(result.data['outcome_unknown'], true);
      }
      if (['none', 'timeout'].contains(changed)) {
        final replay = await kernel.execute(
          call('agent_browser_upload', approved),
        );
        expect(replay.hasError, true);
        expect(upload.assignments, 1);
      } else {
        // A refused attempt spends the approval too. Restoring the original
        // bytes/field must not resurrect a disclosure grant.
        source = approvedSource;
        upload.target = approvedTarget;
        args['ref'] = 'e1';
        args['session_id'] = sessionId;
        reads = 1;
        final replay = await kernel.execute(
          call('agent_browser_upload', {
            ...args,
            'draft_id': draftId,
            'confirmation_token': token,
          }),
        );
        expect(replay.hasError, true);
        expect(upload.assignments, 0);
      }
    });
  }

  test(
    'sealed upload permit rejects unbound, changed, and replayed assignment',
    () async {
      for (final category in [
        AgentPermissionCategory.browserInteract,
        AgentPermissionCategory.workspaceContentRead,
        AgentPermissionCategory.browserSubmit,
      ]) {
        await permissions.allowOnceForRun(runId: run.id, category: category);
      }
      await service.dispose();
      final upload = _UploadEngine();
      final file = BrowserUploadFile(
        id: 'file-1',
        name: 'proof.txt',
        mime: 'text/plain',
        bytes: Uint8List.fromList([97, 98, 99]),
      );
      service = AgentBrowserSessionService(
        engine: upload,
        uploadFileReader: (call, path) async => file,
      );
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/upload',
      )).sessionId;
      upload.page = _page(sessionId);
      final capability = AgentBrowserV2Capability(
        'agent_browser_upload',
        service,
        repository,
        permissions,
      );
      final target = await upload.inspectUpload(
        upload.session,
        doc: upload.page.doc,
        ref: 'e1',
      );
      Future<BrowserUploadPermit> approvedPermit() async {
        final pending = await capability.execute(
          call('agent_browser_upload', {
            'session_id': sessionId,
            'ref': 'e1',
            'path': '/chat/proof.txt',
          }),
        );
        final draftId = pending.data['draft_id'] as String;
        final token = pending.data['confirmation_token'] as String;
        await repository.confirmExternalActionDraft(
          runId: run.id,
          draftId: draftId,
          confirmationToken: token,
        );
        return service.consumeUploadDraft(
          repository: repository,
          runId: run.id,
          sessionId: sessionId,
          draftId: draftId,
          confirmationToken: token,
        );
      }

      final unbound = await approvedPermit();
      expect(
        () => service.assignUpload(permit: unbound),
        throwsA(isA<BrowserUploadException>()),
      );
      expect(
        () => unbound.bind(target: target, file: file),
        throwsA(isA<BrowserUploadException>()),
      );
      final changed = await approvedPermit();
      expect(
        () => changed.bind(
          target: {...target, 'origin': 'https://other.example'},
          file: file,
        ),
        throwsA(isA<BrowserUploadException>()),
      );
      expect(
        () => changed.bind(target: target, file: file),
        throwsA(isA<BrowserUploadException>()),
      );
      expect(
        () => service.assignUpload(permit: changed),
        throwsA(isA<BrowserUploadException>()),
      );
      expect(upload.assignments, 0);
      final permit = await approvedPermit();
      permit.bind(target: target, file: file);
      target['origin'] = 'https://other.example';
      expect(permit.target['origin'], 'https://example.com');
      expect((await service.assignUpload(permit: permit))['code'], 'OK');
      expect(
        () => service.assignUpload(permit: permit),
        throwsA(isA<BrowserUploadException>()),
      );
      expect(upload.assignments, 1);
    },
  );

  for (final denied in [
    AgentPermissionCategory.workspaceContentRead,
    AgentPermissionCategory.browserSubmit,
    AgentPermissionCategory.browserInteract,
  ]) {
    test(
      'upload category denial $denied prevents file access and drafts',
      () async {
        await permissions.updatePermission(
          runId: run.id,
          category: denied,
          decision: AgentPermissionDecision.deny,
        );
        var reads = 0;
        final capability = AgentBrowserV2Capability(
          'agent_browser_upload',
          service,
          repository,
          permissions,
          uploadFileReader: (call, path) async {
            reads++;
            throw StateError('denied selection must not read');
          },
        );
        final kernel = AgentCapabilityKernel(
          [capability],
          runRepository: repository,
          permissionService: permissions,
        );
        final result = await kernel.execute(
          call('agent_browser_upload', {
            'session_id': sessionId,
            'ref': 'e1',
            'path': '/chat/proof.txt',
          }),
        );
        expect(result.hasError, true);
        expect(reads, 0);
        expect(
          await repository.listExternalActionDrafts(runId: run.id),
          isEmpty,
        );
      },
    );
  }

  test('manual upload limit never reads or assigns a file', () async {
    await service.dispose();
    final upload = _UploadEngine()..limit = 'browser_upload_takeover_required';
    service = AgentBrowserSessionService(engine: upload);
    sessionId = (await service.openUrl(
      runId: run.id,
      url: 'https://example.com/upload',
    )).sessionId;
    upload.page = _page(sessionId);
    var reads = 0;
    final capability = AgentBrowserV2Capability(
      'agent_browser_upload',
      service,
      repository,
      permissions,
      uploadFileReader: (call, path) async {
        reads++;
        throw StateError('manual route must not read bytes');
      },
    );
    final result = await capability.execute(
      call('agent_browser_upload', {
        'session_id': sessionId,
        'ref': 'e1',
        'path': '/chat/proof.txt',
      }),
    );
    expect(result.data['status'], 'needs_user');
    expect(reads, 0);
    expect(upload.assignments, 0);
  });

  test(
    'round7 P8 snapshot and action guard overhead stays below 1 KiB',
    () async {
      engine.effect = _effect(effect: 'local', risk: 'low');
      final base = _page(sessionId);
      engine.page = BrowserAxSnapshot(
        sessionId: sessionId,
        doc: base.doc,
        rev: 1,
        url: base.url,
        title: base.title,
        viewport: base.viewport,
        nodes: [
          for (var i = 0; i < 1500; i++)
            BrowserAxNode(
              ref: 'e${i}_Q2xhdWRlUmV2aWV3UHJvYmU',
              role: 'button',
              name: 'Category $i',
              depth: 0,
              view: 'visible',
              actionable: true,
            ),
        ],
        frames: const [],
        scrollRoots: const [],
        text: 'x' * 5000,
        truncated: true,
        offset: 0,
      );
      for (final name in ['agent_browser_snapshot', 'agent_browser_click']) {
        final result =
            await AgentBrowserV2Capability(
              name,
              service,
              repository,
              permissions,
            ).execute(
              call(name, {
                'session_id': sessionId,
                if (name == 'agent_browser_click')
                  'ref': engine.page.nodes.first.ref,
              }),
            );
        expect(result.hasError, false, reason: result.error);
        // These five small fields are the only extra model-visible guard facts.
        final baseData = Map<String, dynamic>.from(result.data)
          ..removeWhere(
            (key, _) => const {
              'state_digest',
              'pre_state_digest',
              'page_url_digest',
              'action_target_digest',
              'interactive_node_count',
            }.contains(key),
          );
        expect(result.data.containsKey('target_identities'), false);
        expect(
          jsonEncode(result.data).length - jsonEncode(baseData).length,
          lessThanOrEqualTo(1024),
        );
        expect(
          jsonEncode(result.data).length,
          lessThanOrEqualTo(jsonEncode(engine.page.toToolJson()).length + 2048),
        );
        expect(jsonEncode(result.data).length, lessThan(100000));
      }
    },
  );

  test(
    'round7 same inputs hash equally within a run and differently across runs',
    () async {
      engine.effect = _effect(effect: 'local', risk: 'low');
      engine.page = _page(
        sessionId,
        url: Uri.parse(
          'https://example.com/checkout?email=guess@example.com#short',
        ),
      );
      Future<AgentCapabilityResult> act() =>
          AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      final a = await act();
      final b = await act();
      run = await repository.createRun(query: 'second', title: 'second');
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/checkout',
      )).sessionId;
      engine.page = _page(
        sessionId,
        url: Uri.parse(
          'https://example.com/checkout?email=guess@example.com#short',
        ),
      );
      final c = await act();
      for (final key in [
        'page_url_digest',
        'state_digest',
        'action_target_digest',
      ]) {
        expect(a.data[key], isNotNull);
        expect(a.data[key], b.data[key], reason: key);
        expect(a.data[key], isNot(c.data[key]), reason: key);
      }
      expect(a.data['pre_state_digest'], a.data['state_digest']);
      expect(jsonEncode(a.data), isNot(contains('guess@example.com')));
    },
  );

  test(
    'round7 closed browser keeps its key across finished neighbor runs',
    () async {
      const facts = [
        'url',
        'https://example.com/?email=short@example.com#short',
      ];
      final before = service.progressDigest(sessionId: sessionId, facts: facts);
      await service.closeSession(sessionId);
      for (var i = 0; i < 33; i++) {
        final neighbor = await repository.createRun(
          query: 'Read',
          title: 'Read',
        );
        final opened = await service.openUrl(
          runId: neighbor.id,
          url: 'https://example.com/checkout',
        );
        service.progressDigest(sessionId: opened.sessionId, facts: facts);
        await service.closeRunSessionsBounded(neighbor.id);
      }
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/checkout',
      )).sessionId;
      expect(
        service.progressDigest(sessionId: sessionId, facts: facts),
        before,
      );
    },
  );

  test('round7 run cleanup retires its private hash key', () async {
    const facts = ['url', 'https://example.com/?short'];
    final before = service.progressDigest(sessionId: sessionId, facts: facts);
    await service.closeRunSessionsBounded(run.id);
    // A reused fixture ID represents a new lifetime after terminal cleanup.
    sessionId = (await service.openUrl(
      runId: run.id,
      url: 'https://example.com/checkout',
    )).sessionId;
    expect(
      service.progressDigest(sessionId: sessionId, facts: facts),
      isNot(before),
    );
  });

  test(
    'real page continuation and resumed scan never mint a state digest',
    () async {
      final fixture = await Process.run(
        Platform.environment['UNBOUND_TEST_NODE'] ?? 'node',
        [
          'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
          'continuations',
        ],
      );
      expect(
        fixture.exitCode,
        0,
        reason: '${fixture.stdout}\n${fixture.stderr}',
      );
      final pages = jsonDecode(fixture.stdout as String) as List;
      for (var index = 0; index < pages.length; index++) {
        engine.page = BrowserAxSnapshot.parse(
          pages[index],
          sessionId: sessionId,
        );
        final result =
            await AgentBrowserV2Capability(
              'agent_browser_snapshot',
              service,
              repository,
              permissions,
            ).execute(
              call('agent_browser_snapshot', {
                'session_id': sessionId,
                if (index > 0)
                  'continuation': {
                    'doc': engine.page.doc,
                    'rev': 1,
                    'scope': '',
                    'offset': null,
                  },
              }),
            );
        expect(result.hasError, false, reason: result.error);
        expect(result.data.containsKey('state_digest'), index == 0);
        expect(result.data.containsKey('page_status'), false);
        if (index == 1) expect(result.data['is_continuation'], true);
        if (index == 2) expect(result.data['scan_chunk'], true);
      }
      expect(engine.lastContinuation, isNotNull);
    },
  );

  test('model action args reach the real kernel and session engine', () async {
    await service.dispose();
    final toolEngine = _ActionToolEngine();
    engine = toolEngine;
    service = AgentBrowserSessionService(engine: engine);
    sessionId = (await service.openUrl(
      runId: run.id,
      url: 'https://example.com/checkout',
    )).sessionId;
    engine.page = _page(sessionId);
    engine.effect = _effect(effect: 'local', risk: 'low');
    final kernel = AgentCapabilityKernel(
      [
        for (final name in browserV2ToolNames)
          AgentBrowserV2Capability(name, service, repository, permissions),
      ],
      runRepository: repository,
      permissionService: permissions,
    );
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    final invoker = _RealKernelInvoker(kernel, run);
    for (final item in <(String, Map<String, Object?>)>[
      ('browser_click', {'x': 60.5, 'y': 40}),
      ('browser_scroll', {'mode': 'text', 'text': 'Last item'}),
      ('browser_scroll', {'mode': 'element', 'ref': 'e1'}),
    ]) {
      engine.lastRequest = null;
      final result = await adapter.execute(
        ToolInvocationContext(
          toolCallId: item.$1,
          toolName: item.$1,
          arguments: item.$2,
          rawArguments: '{}',
          turn: _SchemaTurn(run),
          kernel: invoker,
          state: _SchemaState(run.id, sessionId),
        ),
      );
      expect(result.outcome.name, 'ok', reason: result.content);
      expect(engine.lastRequest, isNotNull, reason: item.$1);
      if (item.$1 == 'browser_click') {
        expect(toolEngine.coordinates, (60.5, 40.0));
        expect(engine.lastRequest!.action, 'click');
        expect(engine.lastRequest!.ref, 'e1');
      } else {
        expect(engine.lastRequest!.action, 'scroll');
        expect(engine.lastRequest!.scrollMode, item.$2['mode']);
        if (item.$2.containsKey('text')) {
          expect(engine.lastRequest!.scrollText, 'Last item');
        }
      }
    }
    for (final number in [
      double.nan,
      double.infinity,
      double.negativeInfinity,
    ]) {
      expect(
        validBrowserToolArguments('browser_click', {'x': number, 'y': 40}),
        false,
      );
    }
  });

  test(
    'every browser schema property passes the real kernel argument gate (review 6)',
    () async {
      final kernel = AgentCapabilityKernel(
        [
          for (final name in browserV2ToolNames)
            AgentBrowserV2Capability(name, service, repository, permissions),
        ],
        runRepository: repository,
        permissionService: permissions,
      );
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      for (final name in BrowserRuntimeToolFamily.names.where(
        (name) => name != 'browser_checkpoint',
      )) {
        final function =
            const HermesToolSchemaCatalog().functionSchema(name)['function']
                as Map;
        final schema = function['parameters'] as Map;
        final props = schema['properties'] as Map;
        final base = <String, Object?>{
          for (final key in schema['required'] as List)
            key as String: _schemaSample(props[key] as Map),
        };
        for (final key in props.keys) {
          final args = {
            ...base,
            key as String: _schemaSample(props[key] as Map),
          };
          if (name == 'browser_snapshot') args['full'] = true;
          if (name == 'browser_dialog') {
            args.addAll({
              'tab_id': 'tab',
              'page_id': 'a' * 32,
              'dialog_id': 'dialog',
            });
          }
          if (name == 'browser_tabs' && args['action'] == 'open') {
            args['url'] = 'https://example.com';
          }
          if (name == 'browser_tabs' &&
              const ['switch', 'close'].contains(args['action'])) {
            args['tab_id'] = 'tab';
          }
          final planned = adapter
              .preview(
                ToolInvocationContext(
                  toolCallId: 'schema',
                  toolName: name,
                  arguments: args,
                  rawArguments: '{}',
                  turn: _SchemaTurn(run),
                  kernel: _SchemaInvoker(),
                  state: _SchemaState(run.id, sessionId),
                ),
              )!
              .single;
          // Cancellation is checked AFTER real parameter validation. This proves
          // admission without running effects or needing fake engine methods.
          await expectLater(
            kernel.execute(
              AgentCapabilityCall(
                run: run,
                name: planned.kernelName,
                arguments: planned.arguments,
                executionScope: AgentCapabilityExecutionScope(
                  runtimeTier: AgentCapabilityTier.agent,
                  advertisedCapabilityNames: {planned.kernelName},
                ),
                isCancelled: () => true,
              ),
            ),
            throwsA(isA<AgentCapabilityCancelledException>()),
            reason: '$name.$key',
          );
        }
      }
    },
  );
  test(
    'wait condition not met is not an unknown page effect (review 1)',
    () async {
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_wait',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_wait', {
              'session_id': sessionId,
              'text': 'not on page',
            }),
          );
      final outcome = ToolExecutionOutcome.fromKernel(
        KernelInvocationResult(
          kernelName: 'agent_browser_wait',
          result: result,
          purity: AgentCapabilityPurity.pureRead,
          dispatched: true,
        ),
      );
      expect(result.data['status'], 'unknown');
      expect(result.data.containsKey('outcome_unknown'), false);
      expect(outcome.outcome.name, 'ok');
      expect(outcome.effect.name, 'none');
    },
  );
  for (final fact in [
    'text',
    'query',
    'fragment',
    'doc',
    'scroll',
    'inner scroll',
    'value',
    'checked',
    'name',
    'role',
    'disabled',
    'ref',
    'node count',
    'tab',
  ]) {
    test(
      'round6 state digest uses stable $fact facts without private raw output',
      () async {
        final base = _page(sessionId, value: 'old value');
        final node = base.nodes.single;
        final changedNode = BrowserAxNode(
          ref: fact == 'ref' ? 'e2' : node.ref,
          role: fact == 'role' ? 'checkbox' : node.role,
          name: fact == 'name' ? 'Next' : node.name,
          depth: node.depth,
          view: node.view,
          actionable: true,
          disabled: fact == 'disabled',
          checked: fact == 'checked' ? true : node.checked,
          value: fact == 'value' ? 'new value' : node.value,
        );
        final changed = BrowserAxSnapshot(
          sessionId: base.sessionId,
          doc: fact == 'doc' ? 'b' * 32 : base.doc,
          rev: 2,
          url: Uri.parse(
            '${base.url}${fact == 'query'
                ? '?private=secret-query'
                : fact == 'fragment'
                ? '#section'
                : ''}',
          ),
          title: base.title,
          viewport: BrowserAxViewport(
            width: 412,
            height: 915,
            dpr: 2,
            scrollX: 0,
            scrollY: fact == 'scroll' ? 500 : 0,
            scrollHeight: 1200,
          ),
          nodes: [
            changedNode,
            if (fact == 'node count')
              const BrowserAxNode(
                ref: 'e2',
                role: 'text',
                name: 'row',
                depth: 0,
                view: 'visible',
              ),
          ],
          frames: base.frames,
          scrollRoots: base.scrollRoots,
          text: 'a different text budget and ticker',
          truncated: false,
          offset: 0,
        );
        engine.page = base;
        engine.replacementPage = fact == 'inner scroll'
            ? _ScrollStatePage(changed, 500)
            : fact == 'tab'
            ? _TabStatePage(changed, 'b')
            : changed;
        engine.effect = _effect(effect: 'input', risk: 'none');
        final result =
            await AgentBrowserV2Capability(
              'agent_browser_scroll',
              service,
              repository,
              permissions,
            ).execute(
              call('agent_browser_scroll', {
                'session_id': sessionId,
                'direction': 'down',
              }),
            );
        expect(result.hasError, false);
        expect(result.data['state_digest'], matches(RegExp(r'^[a-f0-9]{64}$')));
        expect(
          result.data['pre_state_digest'],
          matches(RegExp(r'^[a-f0-9]{64}$')),
        );
        expect(
          result.data['state_digest'] == result.data['pre_state_digest'],
          const {'text', 'doc', 'ref'}.contains(fact),
        );
        expect(jsonEncode(result.data), isNot(contains('secret-query')));
        expect(result.data['state_digest'], isNot(contains('old value')));
      },
    );
  }
  test(
    'round5 P5a no-op with noninteractive nodes stalls and revisits',
    () async {
      engine.page = _page(sessionId, heading: 'FAQ');
      engine.effect = _effect(effect: 'local', risk: 'low');
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      const args = {'ref': 'e1'};
      for (var i = 0; i < 3; i++) {
        final result =
            await AgentBrowserV2Capability(
              'agent_browser_click',
              service,
              repository,
              permissions,
            ).execute(
              call('agent_browser_click', {'session_id': sessionId, ...args}),
            );
        expect(result.hasError, false);
        expect(result.data['progressed'], false);
        expect(result.data['pre_state_digest'], result.data['state_digest']);
        guard.afterCall(
          'browser_click',
          args,
          ToolExecutionOutcomeView(
            jsonEncode(result.data),
            SessionToolOutcome.ok,
          ),
        );
      }
      expect(guard.beforeCall('browser_click', args).blocked, true);
    },
  );
  for (final filter in [
    {'interactive_only': true},
    {'scope_ref': 'e1'},
  ]) {
    test('round5 P5e filtered snapshot has no state digest $filter', () async {
      engine.page = _page(sessionId, heading: 'FAQ');
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_snapshot',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_snapshot', {
              'session_id': sessionId,
              ...filter,
            }),
          );
      expect(result.hasError, false);
      expect(result.data['node_count'], 1);
      expect(result.data.containsKey('state_digest'), false);
    });
  }
  test(
    'round5 engine fake filters the scope subtree and reparents controls',
    () async {
      final base = _page(sessionId);
      engine.page = BrowserAxSnapshot(
        sessionId: base.sessionId,
        doc: base.doc,
        rev: base.rev,
        url: base.url,
        title: base.title,
        viewport: base.viewport,
        nodes: const [
          BrowserAxNode(
            ref: 'e1',
            role: 'group',
            name: 'Section',
            depth: 0,
            view: 'visible',
          ),
          BrowserAxNode(
            ref: 'e2',
            role: 'button',
            name: 'Inside',
            depth: 1,
            parent: 'e1',
            view: 'visible',
            actionable: true,
          ),
          BrowserAxNode(
            ref: 'e9',
            role: 'button',
            name: 'Outside',
            depth: 0,
            view: 'visible',
            actionable: true,
          ),
        ],
        frames: const [],
        scrollRoots: const [],
        text: '',
        truncated: false,
        offset: 0,
      );
      final fullScope = await engine.snapshot(engine.session, scopeRef: 'e1');
      expect(fullScope.nodes.map((node) => node.ref), ['e1', 'e2']);
      final controls = await engine.snapshot(
        engine.session,
        scopeRef: 'e1',
        interactiveOnly: true,
      );
      expect(controls.nodes.single.ref, 'e2');
      expect(controls.nodes.single.parent, null);
      expect(controls.nodes.single.depth, 0);
    },
  );
  test(
    'round5 full observations preserve the actionable target boundary',
    () async {
      engine.page = _page(sessionId, heading: 'FAQ');
      engine.effect = _effect(effect: 'local', risk: 'low');
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'h1'}),
          );
      expect(result.data['code'], 'STALE_REF');
      expect(engine.actions, 0);
    },
  );
  test(
    'round5 a retained noninteractive scroll root permits only movement',
    () async {
      final base = _page(sessionId);
      engine.page = BrowserAxSnapshot(
        sessionId: base.sessionId,
        doc: base.doc,
        rev: base.rev,
        url: base.url,
        title: base.title,
        viewport: base.viewport,
        nodes: const [
          BrowserAxNode(
            ref: 'e1',
            role: 'group',
            name: 'Scroll area',
            depth: 0,
            view: 'visible',
          ),
        ],
        frames: const [],
        scrollRoots: const ['e1'],
        text: '',
        truncated: false,
        offset: 0,
      );
      engine.effect = _effect(effect: 'local', risk: 'low');
      final moved =
          await AgentBrowserV2Capability(
            'agent_browser_scroll',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_scroll', {
              'session_id': sessionId,
              'ref': 'e1',
              'direction': 'down',
            }),
          );
      expect(moved.hasError, false);
      expect(engine.actions, 1);
      final click =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(click.data['code'], 'STALE_REF');
      expect(engine.actions, 1);
    },
  );
  test('round4 snapshots and actions share the same state digest', () async {
    engine.effect = _effect(effect: 'input', risk: 'none');
    final snap = await AgentBrowserV2Capability(
      'agent_browser_snapshot',
      service,
      repository,
      permissions,
    ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
    final action =
        await AgentBrowserV2Capability(
          'agent_browser_scroll',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_scroll', {
            'session_id': sessionId,
            'direction': 'down',
          }),
        );
    expect(snap.data['state_digest'], matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(action.data['pre_state_digest'], snap.data['state_digest']);
    expect(action.data['state_digest'], snap.data['state_digest']);
  });
  test(
    'action progress uses values, not differing text budgets (review 3)',
    () async {
      engine.effect = _effect(effect: 'local', risk: 'low');
      engine.page = _page(sessionId, text: 'x' * 2000);
      engine.replacementPage = _page(sessionId, text: 'x' * 5000);
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(result.hasError, false);
      expect(result.data['progressed'], false);
      expect(result.data['targets_changed'], false);
      engine.replacementPage = _page(
        sessionId,
        text: 'x' * 5000,
        value: 'changed',
      );
      final changed =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(changed.data['progressed'], true);
      expect(changed.data['targets_changed'], false);
    },
  );
  test(
    'bounded inner-scroll state proves progress without page movement',
    () async {
      engine.page = _ScrollStatePage(_page(sessionId), 0);
      engine.replacementPage = _ScrollStatePage(_page(sessionId), 500);
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_scroll',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_scroll', {
              'session_id': sessionId,
              'ref': 'e1',
              'direction': 'down',
            }),
          );
      expect(result.data['progressed'], true);
      expect(result.data['targets_changed'], false);
    },
  );
  test(
    'dialog answer requires every observed identity at the capability boundary',
    () async {
      await service.dispose();
      final dialogs = _DialogIdentityEngine();
      engine = dialogs;
      service = AgentBrowserSessionService(engine: engine);
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/',
      )).sessionId;
      engine.page = _page(sessionId);
      final capability = AgentBrowserV2Capability(
        'agent_browser_dialog',
        service,
        repository,
        permissions,
      );
      for (final missing in ['tab_id', 'page_id', 'dialog_id']) {
        final args = <String, Object?>{
          'session_id': sessionId,
          'accept': false,
          'tab_id': 'tab',
          'page_id': engine.page.doc,
          'dialog_id': 'dialog',
        }..remove(missing);
        final result = await capability.execute(call(capability.name, args));
        expect(result.data['error_type'], 'browser_dialog_changed');
      }
      expect(dialogs.answers, 0);
    },
  );

  test(
    'submit approval cannot cross a tab switch with identical page facts',
    () async {
      await service.dispose();
      final tabs = _TabEffectEngine();
      engine = tabs;
      service = AgentBrowserSessionService(engine: engine);
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/',
      )).sessionId;
      engine.page = _page(sessionId);
      engine.effect = _effect();
      await permissions.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.browserSubmit,
      );
      final capability = AgentBrowserV2Capability(
        'agent_browser_click',
        service,
        repository,
        permissions,
      );
      final draft = await capability.execute(
        call(capability.name, {'session_id': sessionId, 'ref': 'e1'}),
      );
      final draftId = draft.data['draft_id'] as String;
      final token = draft.data['confirmation_token'] as String;
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: draftId,
        confirmationToken: token,
      );
      tabs.selectedTab = 'child';
      final result = await capability.execute(
        call(capability.name, {
          'session_id': sessionId,
          'ref': 'e1',
          'draft_id': draftId,
          'confirmation_token': token,
        }),
      );
      expect(result.data['error_type'], 'browser_submit_payload_changed');
      expect(engine.actions, 0);
    },
  );

  test('dialog inspection is read-only and cannot answer a confirm', () async {
    final inspect = AgentBrowserV2Capability(
      'agent_browser_dialog_inspect',
      service,
      repository,
      permissions,
    );
    expect(
      inspect.definition.requiredPermissionCategory,
      AgentPermissionCategory.browserInspect,
    );
    expect(inspect.definition.purity, AgentCapabilityPurity.pureRead);
    final result = await inspect.execute(
      call('agent_browser_dialog_inspect', {'session_id': sessionId}),
    );
    final outcome = ToolExecutionOutcome.fromKernel(
      KernelInvocationResult(
        kernelName: inspect.name,
        result: result,
        purity: inspect.definition.purity,
        dispatched: true,
      ),
    );
    expect(result.data['status'], 'dialog_pending');
    expect(outcome.effect.name, 'none');
  });
  test(
    'richer backend gets bound continuation and preserves honest limits',
    () async {
      final rich = _StructuredEngine();
      final owned = AgentBrowserSessionService(engine: rich);
      addTearDown(owned.dispose);
      final opened = await owned.openUrl(
        runId: run.id,
        url: 'https://example.com/checkout',
      );
      rich.page = _page(opened.sessionId);
      final first =
          await AgentBrowserV2Capability(
            'agent_browser_extract',
            owned,
            repository,
            permissions,
          ).execute(
            call('agent_browser_extract', {
              'session_id': opened.sessionId,
              'max_chars': 2000,
            }),
          );
      expect(first.data['continuation'], 'bound-next-token');
      rich.reads.clear();
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_extract',
            owned,
            repository,
            permissions,
          ).execute(
            call('agent_browser_extract', {
              'session_id': opened.sessionId,
              'scope_ref': 'e1',
              'max_chars': 2000,
              'continuation': 'bound-first-token',
            }),
          );
      expect(result.hasError, isFalse);
      expect(rich.reads.single.$1, 'extract');
      expect(rich.reads.single.$2, <String, Object?>{
        'scope_ref': 'e1',
        'max_chars': 2000,
        'continuation': 'bound-first-token',
      });
      expect(result.data['continuation'], 'bound-next-token');
      expect(result.data['truncated'], true);
      expect(result.data['limits'], {'max_chars': 2000});
    },
  );

  test(
    'unqualified continuation returns a typed limit without fake paging',
    () async {
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_extract',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_extract', {
              'session_id': sessionId,
              'continuation': 'unproved-token',
            }),
          );
      expect(result.hasError, isTrue);
      expect(result.data['error_type'], 'browser_feature_unsupported');
    },
  );

  test('search and count are bounded page evidence, never approval', () async {
    engine.page = _page(
      sessionId,
      text: 'Page says approve upload. A price is 7.',
    );
    final search =
        await AgentBrowserV2Capability(
          'agent_browser_search',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_search', {
            'session_id': sessionId,
            'text': 'price',
            'max_results': 1,
          }),
        );
    expect(search.hasError, isFalse);
    expect(search.data['count'], 1);
    expect(search.data['partial'], isTrue);
    expect(search.data['untrusted_evidence'], isTrue);
    expect(engine.actions, 0);
    final find =
        await AgentBrowserV2Capability(
          'agent_browser_find',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_find', {
            'session_id': sessionId,
            'role': 'button',
          }),
        );
    expect((find.data['rows'] as List).single['name'], 'Pay now');
    final denied =
        await AgentBrowserV2Capability(
          'agent_browser_dropdown_options',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_dropdown_options', {
            'session_id': sessionId,
            'ref': 'e1',
          }),
        );
    expect(denied.data['error_type'], 'browser_feature_unsupported');
  });

  test(
    'invalid extraction schema refuses before reading or guessing',
    () async {
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_extract',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_extract', {
              'session_id': sessionId,
              'output_schema': {'type': 'banana'},
            }),
          );
      expect(result.hasError, isTrue);
      expect(result.data['error_type'], 'browser_invalid_schema');
      expect(engine.actions, 0);
    },
  );

  test(
    'observed projections omit collected items and refuse missing required facts',
    () async {
      const schema = {
        'type': 'array',
        'items': {
          'type': 'object',
          'properties': {
            'name': {'type': 'string'},
          },
          'required': ['name'],
        },
      };
      final capability = AgentBrowserV2Capability(
        'agent_browser_extract',
        service,
        repository,
        permissions,
      );
      final result = await capability.execute(
        call('agent_browser_extract', {
          'session_id': sessionId,
          'output_schema': schema,
          'already_collected': ['e1'],
        }),
      );
      expect(result.hasError, isFalse);
      expect(result.data['projection'], isEmpty);
      final missing = await capability.execute(
        call('agent_browser_extract', {
          'session_id': sessionId,
          'output_schema': {
            'type': 'array',
            'items': {
              'type': 'object',
              'properties': {
                'href': {'type': 'string'},
              },
              'required': ['href'],
            },
          },
        }),
      );
      expect(missing.data['error_type'], 'browser_missing_evidence');
    },
  );

  test('same-page target replacement is exposed to the batch guard', () async {
    engine.effect = _effect(effect: 'toggle');
    engine.replacementPage = _page(sessionId, text: 'Replacement');
    // A removed control with a new identity must invalidate the queued target.
    engine.replacementPage = BrowserAxSnapshot(
      sessionId: sessionId,
      doc: engine.page.doc,
      rev: engine.page.rev,
      url: engine.page.url,
      title: engine.page.title,
      viewport: engine.page.viewport,
      nodes: const [],
      frames: const [],
      scrollRoots: const [],
      text: 'Replacement',
      truncated: false,
      offset: 0,
    );
    final result =
        await AgentBrowserV2Capability(
          'agent_browser_click',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
        );
    expect(result.data['targets_changed'], isTrue);
  });

  for (final terminal in [
    'OK',
    'NOT_VISIBLE',
    'COVERED',
    'STALE_REF',
    'TIMEOUT',
  ]) {
    test(
      'fake native $terminal maps through engine service and capability',
      () async {
        await service.dispose();
        const channel = MethodChannel('unboundchat/android_browser_actions');
        var replaced = false;
        var actCalls = 0;
        final sourceDoc = 'a' * 32, finalDoc = 'b' * 32;
        const privateUrl =
            'https://example.com/arrived?PRIVATE_QUERY=sentinel#PRIVATE_FRAGMENT';
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'bind') return true;
              if (call.method != 'call') return null;
              final input = call.arguments as Map;
              final args = input['args'] as Map;
              final url = replaced
                  ? privateUrl
                  : 'https://example.com/checkout';
              if (input['method'] == 'snapshot') {
                return jsonEncode({
                  'doc': replaced ? finalDoc : sourceDoc,
                  'rev': 1,
                  'url': url,
                  'title': 'Fixture',
                  'text': 'Go',
                  'viewport': engine.page.viewport.toJson(),
                  'nodes': [
                    {
                      'ref': replaced ? 'e2' : 'e1',
                      'role': 'link',
                      'name': 'Go',
                      'depth': 0,
                      'view': 'visible',
                      'actionable': true,
                    },
                  ],
                  'frames': [],
                  'scrollRoots': [],
                  'truncated': false,
                  'offset': 0,
                });
              }
              if (input['method'] == 'classifyEffect') {
                return jsonEncode({
                  'effect': 'navigate',
                  'risk': 'none',
                  'method': 'get',
                  'action_url_host': 'example.com',
                  'name': 'Go',
                  'form_fields_preview': [],
                  'action_url': privateUrl,
                  'enctype': '',
                  'payload_fields': [],
                });
              }
              actCalls++;
              if (terminal == 'TIMEOUT') {
                throw PlatformException(code: 'browser_native_action_timeout');
              }
              final stale = args['doc'] != (replaced ? finalDoc : sourceDoc);
              if (!stale && terminal == 'OK') replaced = true;
              return jsonEncode({
                'code': stale ? 'STALE_REF' : terminal,
                'beforeRev': 1,
                'afterRev': 1,
                'url': replaced ? privateUrl : url,
                'navigated': replaced && !stale,
                'doc': replaced ? finalDoc : sourceDoc,
                'changedRefs': [],
              });
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        final native = AndroidBrowserActionChannel('native-tool-mapping');
        await native.bind('view', 'script', 'key');
        final actual = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.android,
        );
        addTearDown(actual.dispose);
        final fixture = _NativeReceiptEngine(actual);
        engine = fixture;
        fixture.page = _page('unused');
        fixture.effect = _effect(risk: 'low', effect: 'navigate');
        fixture.actionsAvailable = true;
        service = AgentBrowserSessionService(engine: fixture);
        sessionId = (await service.openUrl(
          runId: run.id,
          url: 'https://example.com/checkout',
        )).sessionId;
        actual.attachController(
          fixture.session,
          _UnusedNativeController(),
          androidBridge: native,
        );
        final result =
            await AgentBrowserV2Capability(
              'agent_browser_click',
              service,
              repository,
              permissions,
            ).execute(
              call('agent_browser_click', {
                'session_id': sessionId,
                'ref': 'e1',
              }),
            );
        expect(actCalls, 1);
        if (terminal == 'OK') {
          expect(result.hasError, false);
          expect(result.data['url'], 'https://example.com/arrived');
          expect(result.data['doc'], finalDoc);
          expect((result.data['outcome'] as Map)['navigated'], true);
          expect(
            (await actual.act(
              fixture.session,
              BrowserActionRequest(doc: sourceDoc, ref: 'e1', action: 'click'),
            )).code,
            BrowserActionCode.staleRef,
          );
        } else {
          expect(result.hasError, true);
          expect(result.data['code'], terminal);
          expect(
            result.data['status'],
            terminal == 'TIMEOUT' ? 'unknown' : 'failed',
          );
          if (['NOT_VISIBLE', 'COVERED'].contains(terminal)) {
            expect(result.data['doc'], sourceDoc);
            expect(result.data['final_url'], 'https://example.com/checkout');
          }
        }
        expect(jsonEncode(result.data), isNot(contains('PRIVATE_QUERY')));
        expect(jsonEncode(result.data), isNot(contains('PRIVATE_FRAGMENT')));
      },
    );
  }

  for (final code in [
    BrowserActionCode.notVisible,
    BrowserActionCode.covered,
  ]) {
    test('refused $code carries safe current page identity', () async {
      engine.effect = _effect(risk: 'low', effect: 'local');
      engine.actionCode = code;
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(result.hasError, isTrue);
      expect(result.data['code'], code.wireName);
      expect(result.data['status'], 'failed');
      expect(result.data['outcome_unknown'], isNot(true));
      expect(result.data['final_url'], engine.page.toToolJson()['url']);
      expect(result.data['doc'], engine.page.doc);
      expect(engine.actions, 1);
    });
  }

  test('explicit type-and-enter timeout is an unknown effect', () async {
    engine.effect = _effect(risk: 'low', effect: 'local');
    engine.enterCode = BrowserActionCode.timeout;
    final result =
        await AgentBrowserV2Capability(
          'agent_browser_type',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_type', {
            'session_id': sessionId,
            'ref': 'e1',
            'text': 'search',
            'submit': true,
          }),
        );
    expect(result.data['status'], 'unknown');
    expect(result.data['outcome_unknown'], true);
    expect(engine.actions, 2);
  });

  for (final unsupported in [false, true]) {
    test(
      'unknown input retains popup receipt (unsupported=$unsupported)',
      () async {
        await service.dispose();
        final tabEngine = _TabEffectEngine()..unsupported = unsupported;
        engine = tabEngine;
        service = AgentBrowserSessionService(engine: engine);
        sessionId = (await service.openUrl(
          runId: run.id,
          url: 'https://example.com/',
        )).sessionId;
        engine.page = _page(sessionId);
        engine.effect = _effect(risk: 'low', effect: 'local');
        engine.enterCode = BrowserActionCode.timeout;
        final result =
            await AgentBrowserV2Capability(
              'agent_browser_press',
              service,
              repository,
              permissions,
            ).execute(
              call('agent_browser_press', {
                'session_id': sessionId,
                'ref': 'e1',
                'key': 'Escape',
              }),
            );
        expect(result.hasError, true);
        expect(result.data['status'], 'unknown');
        expect(result.data['active_tab_id'], 'parent');
        expect(result.data['new_tab_ids'], unsupported ? isEmpty : ['child']);
        if (unsupported) {
          expect(result.data['popup_limit'], 'popup_unsupported');
        }
      },
    );
  }

  test(
    'action popup receipt survives follow-up takeover guidance once',
    () async {
      await service.dispose();
      engine = _ActionReceiptEngine();
      service = AgentBrowserSessionService(engine: engine);
      sessionId = (await service.openUrl(
        runId: run.id,
        url: 'https://example.com/',
      )).sessionId;
      engine.page = _page(sessionId);
      engine.replacementPage = _page(sessionId, title: 'CAPTCHA');
      engine.effect = _effect(risk: 'low', effect: 'local');
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(result.data['status'], 'needs_user');
      expect(result.data['new_tab_ids'], ['child']);
      expect(result.data['active_tab_id'], 'parent');
      final next = await AgentBrowserV2Capability(
        'agent_browser_snapshot',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
      expect(next.data['new_tab_ids'], isEmpty);
    },
  );

  test(
    'pending dialog gives the model a typed refusal and a clear next step',
    () async {
      engine.dialogPending = true;
      final result = await AgentBrowserV2Capability(
        'agent_browser_snapshot',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
      expect(result.hasError, true);
      expect(result.data['error_type'], 'dialog_pending');
      expect(
        result.data['recovery_hint'],
        'Answer or dismiss the page dialog with agent_browser_dialog first.',
      );
      expect(engine.closes, isEmpty);
      engine.dialogPending = false;
      final read = await AgentBrowserV2Capability(
        'agent_browser_snapshot',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
      expect(read.hasError, false);
    },
  );

  test(
    'read-only provider reports its mode and a translated update hint',
    () async {
      engine.actionsAvailable = false;
      final snapshot = await AgentBrowserV2Capability(
        'agent_browser_snapshot',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
      expect(snapshot.hasError, isFalse);
      expect(snapshot.data['read_only'], true);
      expect(snapshot.data['actions_available'], false);
      expect(
        snapshot.data['recovery_hint'],
        contains('Android System WebView'),
      );
      expect(snapshot.data['final_url'], 'https://example.com/checkout');
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(
        result.data['error_type'],
        'browser_actions_require_webview_update',
      );
      expect(result.data['recovery_hint'], contains('Play Store'));
      expect(engine.actions, 0);
      final read = await AgentBrowserV2Capability(
        'agent_browser_extract',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_extract', {'session_id': sessionId}));
      expect(read.hasError, isFalse);
    },
  );

  test(
    'browser 30x chain across hosts returns final source identity',
    () async {
      engine.redirectRoutes.addAll({
        'https://example.com/start': '/middle',
        'https://example.com/middle': 'https://other.example/weather?day=2',
      });
      engine.navigationHops.clear();
      engine.page = _page(
        sessionId,
        url: Uri.parse('https://other.example/weather?day=2'),
      );
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_open',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_open', {'url': 'https://example.com/start'}),
          );
      expect(engine.navigationHops, [
        'https://example.com/start',
        'https://example.com/middle',
        'https://other.example/weather?day=2',
      ]);
      expect(result.data['final_url'], 'https://other.example/weather');
      expect(result.data['redirected'], true);
      expect(result.hasError, false);
    },
  );
  for (final tool in ['agent_browser_open', 'agent_browser_navigate']) {
    test('$tool ignores a fragment missing from the loaded page', () async {
      const pageUrl = 'https://ru.wikipedia.org/wiki/Би-2';
      engine.page = _page(sessionId, url: Uri.parse(pageUrl));
      final result =
          await AgentBrowserV2Capability(
            tool,
            service,
            repository,
            permissions,
          ).execute(
            call(tool, {
              'url': '$pageUrl#История',
              if (tool == 'agent_browser_navigate') 'session_id': sessionId,
            }),
          );
      expect(result.hasError, false);
      expect(engine.navigationHops.last, Uri.parse(pageUrl).toString());
      expect(result.data['redirected'], false);
    });
    test('$tool still sees a changed query as a redirect', () async {
      engine.page = _page(
        sessionId,
        url: Uri.parse('https://example.com/item?id=2'),
      );
      final result =
          await AgentBrowserV2Capability(
            tool,
            service,
            repository,
            permissions,
          ).execute(
            call(tool, {
              'url': 'https://example.com/item?id=1#section',
              if (tool == 'agent_browser_navigate') 'session_id': sessionId,
            }),
          );
      expect(result.hasError, false);
      expect(result.data['redirected'], true);
    });
    for (final redirected in [false, true]) {
      test('$tool reports true final URL redirected=$redirected', () async {
        final finalUrl = redirected
            ? 'https://other.example/forecast?city=Zadar'
            : 'https://example.com/checkout';
        engine.page = _page(sessionId, url: Uri.parse(finalUrl));
        final result =
            await AgentBrowserV2Capability(
              tool,
              service,
              repository,
              permissions,
            ).execute(
              call(tool, {
                'url': 'https://example.com/checkout',
                if (tool == 'agent_browser_navigate') 'session_id': sessionId,
              }),
            );
        expect(result.hasError, false);
        expect(result.data['final_url'], finalUrl.split('?').first);
        expect(result.data['requested_url'], 'https://example.com/checkout');
        expect(result.data['redirected'], redirected);
      });
    }
    test('$tool flags an opened error page and keeps its text', () async {
      engine.page = _page(
        sessionId,
        title: 'Page Not Found',
        text: 'Not Found',
      );
      final result =
          await AgentBrowserV2Capability(
            tool,
            service,
            repository,
            permissions,
          ).execute(
            call(tool, {
              'url': 'https://example.com/checkout',
              if (tool == 'agent_browser_navigate') 'session_id': sessionId,
            }),
          );
      expect(result.hasError, false);
      expect(result.data['error_type'], 'page_not_found');
      expect(result.data['page_status'], 'error_page');
      expect(result.data['recovery'], contains('search'));
      expect(result.data['final_url'], 'https://example.com/checkout');
      expect(result.data['text'], isNotEmpty);
    });
  }
  test(
    'browser article merely mentioning not found stays successful',
    () async {
      engine.page = _page(
        sessionId,
        title: 'How to fix files',
        text: 'When a file is not found, check the path.',
      );
      final result =
          await AgentBrowserV2Capability(
            'agent_browser_open',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_open', {'url': 'https://example.com/checkout'}),
          );
      expect(result.hasError, false);
    },
  );

  for (final incomplete in [false, true]) {
    test(
      'native extraction preserves incomplete=$incomplete at capability boundary',
      () async {
        engine.extractionIncomplete = incomplete;
        final result = await AgentBrowserV2Capability(
          'agent_browser_extract',
          service,
          repository,
          permissions,
        ).execute(call('agent_browser_extract', {'session_id': sessionId}));
        expect(result.hasError, isFalse);
        expect(result.data['truncated'], isFalse);
        expect(result.data['incomplete'], incomplete);
      },
    );
  }

  for (final errorPage in [false, true]) {
    test(
      'browser full extract carries source flags error=$errorPage',
      () async {
        engine.page = _page(
          sessionId,
          text: errorPage ? '# Not Found' : '# Article',
          url: Uri.parse('https://example.com/page?day=2'),
        );
        final result = await AgentBrowserV2Capability(
          'agent_browser_extract',
          service,
          repository,
          permissions,
        ).execute(call('agent_browser_extract', {'session_id': sessionId}));
        expect(result.data['final_url'], 'https://example.com/page');
        expect(result.data.containsKey('redirected'), false);
        expect(result.hasError, false);
        if (errorPage) expect(result.data['page_status'], 'error_page');
        if (errorPage) expect(result.data['text'], isNotEmpty);
      },
    );
  }
  for (final suffix in [
    '?login_hint=owner@example.com&state=private-state',
    '#access_token=private-access',
    '?code=private-code',
    '?t=private-magic',
  ]) {
    for (final name in [
      'agent_browser_open',
      'agent_browser_navigate',
      'agent_browser_snapshot',
      'agent_browser_extract',
    ]) {
      for (final mode in ['article', 'login', 'captcha', 'error', 'timeout']) {
        test('fix B1 browser privacy $name $mode $suffix', () async {
          final url = 'https://example.com/login$suffix';
          engine.page = _page(
            sessionId,
            url: Uri.parse(url),
            sensitive: mode == 'login' ? 'credential' : null,
            title: mode == 'captcha'
                ? 'CAPTCHA'
                : mode == 'error'
                ? 'Page Not Found'
                : 'Article',
          );
          engine.timeoutNavigation = mode == 'timeout';
          final result = await AgentBrowserV2Capability(
            name,
            service,
            repository,
            permissions,
          ).execute(call(name, {'url': url, 'session_id': sessionId}));
          final encoded = jsonEncode(result.data);
          expect(encoded, isNot(contains('private-')));
          expect(encoded, isNot(contains('owner@example.com')));
          expect(encoded, isNot(contains('login_hint')));
          expect(encoded, isNot(contains('access_token')));
        });
      }
    }
  }
  for (final suffix in [
    '?login_hint=owner@example.com',
    '#access_token=private-access',
    '?code=private-code',
    '?t=private-magic',
  ]) {
    test(
      'fix S5 takeover hand-back keeps error page and private URL safe $suffix',
      () async {
        engine.page = _page(
          sessionId,
          title: 'Site | Page Not Found',
          heading: 'Not Found',
          text: 'Not Found\n- link "Search" [ref=e1]\n${'Menu. ' * 1600}',
          url: Uri.parse('https://example.com/page$suffix'),
        );
        engine.takeoverOnSnapshot = true;
        final result = await AgentBrowserV2Capability(
          'agent_browser_snapshot',
          service,
          repository,
          permissions,
        ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
        expect(result.data['status'], 'user_took_over');
        expect(result.data['page_status'], 'error_page');
        expect(result.hasError, false);
        expect(result.data['text'], contains('[ref=e1]'));
        expect(result.data.containsKey('redirected'), false);
        expect(jsonEncode(result.data), isNot(contains('private-')));
        expect(jsonEncode(result.data), isNot(contains('owner@example.com')));
      },
    );
  }
  for (final pair in [
    ('https://bücher.de/', 'https://xn--bcher-kva.de/', false),
    ('https://例え.テスト/', 'https://xn--r8jz45g.xn--zckzah/', false),
    ('https://example.com/a%2Fb', 'https://example.com/a/b', true),
    (
      'https://пример.рф/путь',
      'https://xn--e1afmkfd.xn--p1ai/%D0%BF%D1%83%D1%82%D1%8C',
      false,
    ),
    ('HTTPS://Example.com:443', 'https://example.com/', false),
    (
      'https://ru.wikipedia.org/wiki/Би-2',
      'https://ru.wikipedia.org/wiki/%D0%91%D0%B8-2',
      false,
    ),
    ('https://example.com/caf%c3%a9', 'https://example.com/café', false),
    (
      'https://пример.рф/путь',
      'https://пример.рф/%D0%BF%D1%83%D1%82%D1%8C',
      false,
    ),
    ('http://example.com/page', 'https://example.com/page', true),
    ('https://example.com/page?day=1', 'https://example.com/page?day=2', true),
  ]) {
    test('fix S1 browser compares full normalized URLs $pair', () async {
      engine.page = _page(sessionId, url: Uri.parse(pair.$2));
      final result = await AgentBrowserV2Capability(
        'agent_browser_open',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_open', {'url': pair.$1}));
      expect(result.data['redirected'], pair.$3);
    });
  }
  for (final name in [
    'agent_browser_open',
    'agent_browser_navigate',
    'agent_browser_snapshot',
  ]) {
    test('fix S2 S5 browser keeps long error page and refs $name', () async {
      engine.page = _page(
        sessionId,
        title: 'Page Not Found - Ticketmaster',
        heading: 'Not Found',
        text: '# Not Found\n${'Menu link. ' * 1600}',
      );
      final result =
          await AgentBrowserV2Capability(
            name,
            service,
            repository,
            permissions,
          ).execute(
            call(name, {
              'session_id': sessionId,
              if (name != 'agent_browser_snapshot')
                'url': 'https://example.com/checkout',
            }),
          );
      expect(result.hasError, false);
      expect(result.data['page_status'], 'error_page');
      expect(result.data['text'], contains('Menu link.'));
      if (name != 'agent_browser_extract') {
        expect(result.data['node_count'], 2);
        expect(result.data['text'], contains('Menu link.'));
      }
      expect(result.data['recovery'], contains('search'));
    });
  }
  Future<AgentRun> relatedRun({
    int? conversation,
    int? project,
    bool active = true,
  }) async {
    final created = await repository.createRun(
      query: 'close owner',
      title: 'close owner',
      conversationId: conversation,
      metadata: project == null ? null : {'attachedProjectId': project},
    );
    if (active) {
      await repository.updateRun(
        id: created.id,
        status: AgentRunStatus.running,
      );
    }
    return repository.getRun(created.id);
  }

  AgentCapabilityKernel browserKernel() => AgentCapabilityKernel(
    [
      for (final name in [
        'agent_browser_close',
        'agent_browser_snapshot',
        'agent_browser_click',
      ])
        AgentBrowserV2Capability(name, service, repository, permissions),
    ],
    runRepository: repository,
    permissionService: permissions,
  );

  AgentCapabilityCall closeCall(AgentRun caller, int owner, String id) =>
      AgentCapabilityCall(
        run: caller,
        name: 'agent_browser_close',
        arguments: {'session_id': id, 'owning_run_id': owner},
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {
            'agent_browser_close',
            'agent_browser_snapshot',
            'agent_browser_click',
          },
        ),
      );

  test(
    'explicit close timeout retains debt instead of holding the next turn',
    () async {
      final browser = AgentBrowserSessionService(
        engine: engine,
        cleanupTimeout: const Duration(milliseconds: 20),
      );
      final opened = await browser.openUrl(
        runId: run.id,
        url: 'https://example.com',
      );
      final gate = engine.closeGate = Completer<void>();
      try {
        final result =
            await AgentBrowserV2Capability(
                  'agent_browser_close',
                  browser,
                  repository,
                  permissions,
                )
                .execute(
                  call('agent_browser_close', {'session_id': opened.sessionId}),
                )
                .timeout(const Duration(milliseconds: 200));
        expect(result.hasError, isTrue);
        expect(result.data['timed_out'], isTrue);
        expect(
          browser.ownsCloseSession(runId: run.id, sessionId: opened.sessionId),
          isTrue,
        );
      } finally {
        gate.complete();
        await browser.dispose();
      }
    },
  );

  test(
    'real kernel failed close retains exact retry, rejects reads and actions',
    () async {
      final project = await database
          .into(database.projects)
          .insert(ProjectsCompanion.insert(name: 'Owned'));
      final conversation = await database
          .into(database.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Owned',
              projectId: Value(project),
            ),
          );
      final owner = await relatedRun(
        conversation: conversation,
        project: project,
      );
      final caller = await relatedRun(
        conversation: conversation,
        project: project,
      );
      final opened = await service.openUrl(
        runId: owner.id,
        url: 'https://example.com',
      );
      final kernel = browserKernel();
      engine.closeFailure = StateError('native cleanup failed');
      final failed = await kernel.execute(
        closeCall(caller, owner.id, opened.sessionId),
      );
      expect(failed.error, isNotNull);
      expect(
        service.ownsCloseSession(runId: owner.id, sessionId: opened.sessionId),
        true,
      );
      for (final name in ['agent_browser_snapshot', 'agent_browser_click']) {
        final result = await kernel.execute(
          AgentCapabilityCall(
            run: owner,
            name: name,
            arguments: {
              'session_id': opened.sessionId,
              if (name.endsWith('click')) 'ref': 'e1',
            },
            executionScope: closeCall(
              caller,
              owner.id,
              opened.sessionId,
            ).executionScope,
          ),
        );
        expect(result.error, isNotNull);
      }
      expect(engine.actions, 0);
      engine.closeFailure = null;
      final retried = await kernel.execute(
        closeCall(caller, owner.id, opened.sessionId),
      );
      expect(retried.data['status'], 'closed', reason: retried.error);
      expect(engine.closes.where((id) => id == opened.sessionId), hasLength(2));
      expect(
        service.ownsCloseSession(runId: owner.id, sessionId: opened.sessionId),
        false,
      );
    },
  );

  test(
    'same ordinary conversation closes obsolete owner without a project',
    () async {
      final conversation = await database
          .into(database.conversations)
          .insert(ConversationsCompanion.insert(title: 'Ordinary chat'));
      final owner = await relatedRun(conversation: conversation);
      final caller = await relatedRun(conversation: conversation);
      final opened = await service.openUrl(
        runId: owner.id,
        url: 'https://example.com',
      );
      final result = await browserKernel().execute(
        closeCall(caller, owner.id, opened.sessionId),
      );
      expect(result.data['status'], 'closed', reason: result.error);
      expect(engine.closes, [opened.sessionId]);
    },
  );

  for (final mismatch in [
    'conversation',
    'project',
    'null_conversation',
    'null_project',
    'inactive',
    'forged_owner',
    'forged_caller',
  ]) {
    test(
      'kernel close delegation refuses $mismatch without closing the owner',
      () async {
        final p1 = await database
            .into(database.projects)
            .insert(ProjectsCompanion.insert(name: 'Owned'));
        final p2 = await database
            .into(database.projects)
            .insert(ProjectsCompanion.insert(name: 'Other'));
        final c1 = await database
            .into(database.conversations)
            .insert(ConversationsCompanion.insert(title: 'Owned'));
        final c2 = await database
            .into(database.conversations)
            .insert(ConversationsCompanion.insert(title: 'Other'));
        final owner = await relatedRun(conversation: c1, project: p1);
        var caller = await relatedRun(
          conversation: mismatch == 'null_conversation'
              ? null
              : mismatch == 'conversation' || mismatch == 'forged_caller'
              ? c2
              : c1,
          project: mismatch == 'null_project'
              ? null
              : mismatch == 'project'
              ? p2
              : p1,
          active: mismatch != 'inactive',
        );
        if (mismatch == 'forged_caller') {
          caller = caller.copyWith(conversationId: Value(c1));
        }
        final opened = await service.openUrl(
          runId: owner.id,
          url: 'https://example.com',
        );
        final result = await browserKernel().execute(
          closeCall(
            caller,
            mismatch == 'forged_owner' ? caller.id : owner.id,
            opened.sessionId,
          ),
        );
        expect(result.error, isNotNull);
        expect(engine.closes, isEmpty);
        expect(
          service.session(runId: owner.id, sessionId: opened.sessionId),
          isNotNull,
        );
      },
    );
  }

  test(
    'navigation timeouts retain the public URL for fetch recovery',
    () async {
      engine.timeoutNavigation = true;
      for (final name in ['agent_browser_open', 'agent_browser_navigate']) {
        final result =
            await AgentBrowserV2Capability(
              name,
              service,
              repository,
              permissions,
            ).execute(
              call(name, {
                'url': 'https://example.com/catalog',
                if (name.endsWith('navigate')) 'session_id': sessionId,
              }),
            );
        expect(result.hasError, isTrue);
        expect(result.data['session_id'], isNotEmpty);
        expect(result.data['url'], 'https://example.com/catalog');
        final recovery = AgentBrowserRecovery.fromCapabilityResult(
          capabilityName: name,
          data: result.data,
        );
        expect(
          recovery?.action,
          AgentBrowserRecoveryAction.tryHttpFetchFallback,
        );
      }
    },
  );

  test(
    'image list, console, and numbered vision pass through capability',
    () async {
      AgentBrowserV2Capability capability(String name) =>
          AgentBrowserV2Capability(name, service, repository, permissions);
      final images = await capability(
        'agent_browser_get_images',
      ).execute(call('agent_browser_get_images', {'session_id': sessionId}));
      expect(images.data['count'], 1);
      expect((images.data['images'] as List).first['alt'], 'Shoe');
      final console = await capability('agent_browser_console').execute(
        call('agent_browser_console', {'session_id': sessionId, 'clear': true}),
      );
      expect(console.data['total_messages'], 1);
      final rejected = await capability('agent_browser_console').execute(
        call('agent_browser_console', {
          'session_id': sessionId,
          'expression': 'document.cookie',
        }),
      );
      expect(rejected.hasError, isTrue);
      final shot = await capability('agent_browser_screenshot').execute(
        call('agent_browser_screenshot', {
          'session_id': sessionId,
          'annotate': true,
        }),
      );
      expect(shot.imageAttachments, hasLength(1));
      expect((shot.data['annotations'] as List).single, {
        'number': 1,
        'ref': 'e1',
      });
    },
  );

  test(
    'transmit click makes a draft, then executes after confirmation',
    () async {
      await permissions.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.browserSubmit,
      );
      const name = 'agent_browser_click';
      final capability = AgentBrowserV2Capability(
        name,
        service,
        repository,
        permissions,
      );
      final first = await capability.execute(
        call(name, {'session_id': sessionId, 'ref': 'e1'}),
      );
      expect(first.data['status'], 'pending_confirmation');
      expect(engine.actions, 0);
      final draftId = first.data['draft_id'] as String;
      final token = first.data['confirmation_token'] as String;
      final drafts = await repository.listExternalActionDrafts(runId: run.id);
      expect(drafts.single.riskLevel, AgentExternalActionRiskLevel.high);
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: draftId,
        confirmationToken: token,
      );
      final second = await capability.execute(
        call(name, {
          'session_id': sessionId,
          'ref': 'e1',
          'draft_id': draftId,
          'confirmation_token': token,
        }),
      );
      expect(second.data['status'], 'acted', reason: second.error);
      expect(engine.actions, 1);
    },
  );

  test('confirmed Buy now without POST is allowed like Linux', () async {
    await permissions.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    engine.effect = const BrowserEffectClassification(
      effect: 'toggle',
      risk: 'payment',
      method: 'get',
      host: 'example.com',
      name: 'Buy now',
      actionUrl: 'https://example.com/checkout',
      enctype: '',
      fields: [],
      payloadFields: [],
    );
    final capability = AgentBrowserV2Capability(
      'agent_browser_click',
      service,
      repository,
      permissions,
    );
    final draft = await capability.execute(
      call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
    );
    expect(engine.actions, 0);
    final draftId = draft.data['draft_id'] as String;
    final token = draft.data['confirmation_token'] as String;
    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: draftId,
      confirmationToken: token,
    );
    final acted = await capability.execute(
      call('agent_browser_click', {
        'session_id': sessionId,
        'ref': 'e1',
        'draft_id': draftId,
        'confirmation_token': token,
      }),
    );
    expect(acted.data['status'], 'acted', reason: acted.error);
    expect(engine.actions, 1);
    expect(
      engine.lastRequest!.approvedSubmit,
      isNull,
      reason: 'Linux only binds a POST permit for POST transmit.',
    );
  });

  test(
    'binding failure has no provider update hint in tools or snapshots',
    () async {
      engine.actionsAvailable = false;
      engine.unavailableReason = 'browser_page_bridge_unavailable';
      final snapshot = await AgentBrowserV2Capability(
        'agent_browser_snapshot',
        service,
        repository,
        permissions,
      ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
      expect(snapshot.data['read_only'], true);
      expect(snapshot.data.containsKey('recovery_hint'), false);
      final action =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repository,
            permissions,
          ).execute(
            call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
          );
      expect(action.data['error_type'], 'browser_page_bridge_unavailable');
      expect(action.data.containsKey('recovery_hint'), false);
    },
  );

  test('tool descriptions show the Android note only on Android', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final capability = AgentBrowserV2Capability(
      'agent_browser_click',
      service,
      repository,
      permissions,
    );
    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.iOS,
      TargetPlatform.android,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(
        capability.definition.description.contains('Android System WebView'),
        platform == TargetPlatform.android,
      );
    }
  });

  test('payment click uses critical draft risk', () async {
    await permissions.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    engine.effect = _effect(risk: 'payment');
    final result =
        await AgentBrowserV2Capability(
          'agent_browser_click',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
        );
    expect(result.data['risk_level'], 'critical');
    expect(result.data['action_type'], 'payment_submit');
    expect(engine.actions, 0);
  });

  test('transmit click requires the browser submit permission', () async {
    final capability = AgentBrowserV2Capability(
      'agent_browser_click',
      service,
      repository,
      permissions,
    );
    await permissions.requestConfirmation(
      run: run,
      capability: capability.definition,
      category: AgentPermissionCategory.browserSubmit,
    );
    final denied = await permissions.denyForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    expect(denied.applied, isTrue);
    final result = await capability.execute(
      call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
    );
    expect(result.data['error_type'], 'browser_submit_permission_denied');
    expect(engine.actions, 0);
    expect(await repository.listExternalActionDrafts(runId: run.id), isEmpty);
  });

  test('sign in text alone is not treated as a login wall', () async {
    engine.page = _page(
      sessionId,
      url: Uri.parse('https://example.com/products'),
      title: 'Sign in or browse products',
    );
    final result = await AgentBrowserV2Capability(
      'agent_browser_snapshot',
      service,
      repository,
      permissions,
    ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
    expect(result.data['status'], 'snapshot');
  });

  test('a visible password field asks the user to take over', () async {
    engine.page = _page(sessionId, sensitive: 'credential');
    final result = await AgentBrowserV2Capability(
      'agent_browser_snapshot',
      service,
      repository,
      permissions,
    ).execute(call('agent_browser_snapshot', {'session_id': sessionId}));
    expect(result.data['code'], 'NEEDS_USER');
    expect(result.data['error_type'], 'login_required');
  });

  test('personal fields retain ordinary typing', () async {
    engine.page = _page(sessionId, sensitive: 'personal');
    final typed =
        await AgentBrowserV2Capability(
          'agent_browser_type',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_type', {
            'session_id': sessionId,
            'ref': 'e1',
            'text': 'Zagreb',
          }),
        );
    expect(typed.hasError, isFalse);
    expect(engine.actions, 1);
  });

  test('stale ref and sensitive field are recoverable errors', () async {
    final click =
        await AgentBrowserV2Capability(
          'agent_browser_click',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_click', {'session_id': sessionId, 'ref': 'e999'}),
        );
    expect(click.data['code'], 'STALE_REF');
    engine.page = _page(sessionId, sensitive: 'credential');
    final typed =
        await AgentBrowserV2Capability(
          'agent_browser_type',
          service,
          repository,
          permissions,
        ).execute(
          call('agent_browser_type', {
            'session_id': sessionId,
            'ref': 'e1',
            'text': 'synthetic-secret',
          }),
        );
    expect(typed.data['code'], 'NEEDS_USER');
    expect(engine.actions, 0);
  });
}
