// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';

import '../../../../../helpers/test_database.dart';

class _PageEngine extends Fake
    implements BrowserSessionEngine, BrowserAxSessionEngine {
  _PageEngine(this.kind, {this.trace});

  final String kind;
  final List<Map<String, dynamic>>? trace;
  var reads = 0, actions = 0;
  String value = '';
  late BrowserSession session;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    session = BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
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
    reads++;
    if (trace != null) {
      return BrowserAxSnapshot.parse(trace![actions], sessionId: session.id);
    }
    final clock = switch (kind) {
      'clock' || 'form' => 'Clock 12:04:${reads.toString().padLeft(2, '0')}',
      'relative' => 'Updated $reads seconds ago',
      'countdown' => '$reads seconds remaining',
      _ => 'Ticker item $reads',
    };
    return BrowserAxSnapshot.parse({
      'doc': 'a' * 32,
      'rev': reads,
      'url': 'https://example.com/catalog',
      'title': 'Catalog',
      'viewport': {
        'w': 400,
        'h': 900,
        'dpr': 1,
        'scrollX': 0,
        'scrollY': 0,
        'scrollHeight': 1200,
      },
      'nodes': [
        {
          'ref': 'e1',
          'role': 'button',
          'name': 'Next',
          'depth': 0,
          'view': 'visible',
          'actionable': true,
        },
        {
          'ref': kind == 'rotating' ? 'e${reads + 5}' : 'e2',
          'role': 'paragraph',
          'name': clock,
          'depth': 0,
          'view': 'visible',
        },
        {
          'ref': 'e3',
          'role': 'paragraph',
          'name': switch (kind) {
            'carousel' => 'Slide $actions',
            // A timetable's "Later departures" changes only its hh:mm times.
            'timetable' => '${10 + actions}:30',
            _ => 'Stable content',
          },
          'depth': 0,
          'view': 'visible',
        },
        {
          'ref': 'e4',
          'role': 'textbox',
          'name': 'Search',
          'value': value,
          'depth': 0,
          'view': 'visible',
          'actionable': true,
        },
      ],
      'frames': [],
      'scrollRoots': [],
      'text': 'Catalog $clock',
      'truncated': false,
      'offset': 0,
    }, sessionId: session.id);
  }

  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => const BrowserEffectClassification(
    effect: 'toggle',
    risk: 'none',
    method: 'get',
    host: 'example.com',
    name: 'Next',
    fields: [],
    actionUrl: '',
    enctype: '',
    payloadFields: [],
  );

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    actions++;
    if (request.action == 'type') value = request.text!;
    return BrowserActionOutcome(
      code: BrowserActionCode.ok,
      beforeRev: reads,
      afterRev: reads + 1,
      url: session.currentUrl!,
      navigated: false,
      changedRefs: const [],
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {}
}

void main() {
  for (final kind in [
    'clock',
    'relative',
    'countdown',
    'ticker',
    'rotating',
    'carousel',
    'form',
  ]) {
    test('$kind: no-action noise cannot release a stalled action', () async {
      await _exercise(
        _PageEngine(kind),
        progressing: kind == 'carousel' || kind == 'form',
      );
    });
  }

  test('timetable: hh:mm times changed by an action are progress', () async {
    await _exercise(_PageEngine('timetable'), progressing: true);
  });

  for (final kind in ['clock', 'relative', 'countdown']) {
    test('$kind: time text is noise even without an earlier read', () async {
      await _exercise(
        _PageEngine(kind),
        progressing: false,
        initialRead: false,
      );
    });
  }

  test('real page script: load more beyond 3000 nodes stays progress', () async {
    final result = await Process.run(
      Platform.environment['UNBOUND_TEST_NODE'] ?? 'node',
      ['test/unit/services/agent/runtime/loop/capped_progress_fixture.mjs'],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    final trace = (jsonDecode(result.stdout as String) as List)
        .cast<Map<String, dynamic>>();
    expect(trace.first['nodes'], hasLength(3000));
    expect(trace.every((page) => page['scanLimited'] == true), true);
    expect(trace.every((page) => page['contentSignal'] == null), true);
    // All emitted names/values are identical. Only the real page extent grows.
    List<Object?> content(Map<String, dynamic> page) => [
      for (final node in page['nodes'] as List)
        [node['role'], node['name'], node['value']],
    ];
    expect(content(trace.last), content(trace.first));
    await _exercise(_PageEngine('capped', trace: trace), progressing: true);
  });
}

Future<void> _exercise(
  _PageEngine engine, {
  required bool progressing,
  bool initialRead = true,
}) async {
  final db = createTestDatabase();
  final runs = AgentRunRepository(db);
  final browser = AgentBrowserSessionService(engine: engine);
  addTearDown(() async {
    await browser.dispose();
    await db.close();
  });
  final run = await runs.createRun(query: 'Browse', title: 'Browse');
  final permissions = AgentPermissionService(runs);
  final opened = await browser.openUrl(
    runId: run.id,
    url: 'https://example.com/catalog',
  );
  final guard = ToolCallGuardrailController(hardStopEnabled: true);
  Future<AgentCapabilityResult> invoke(
    String name,
    Map<String, Object?> args,
  ) async {
    final tool = 'agent_$name';
    final result =
        await AgentBrowserV2Capability(
          tool,
          browser,
          runs,
          permissions,
        ).execute(
          AgentCapabilityCall(
            run: run,
            name: tool,
            arguments: {'session_id': opened.sessionId, ...args},
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: {tool},
            ),
          ),
        );
    expect(result.hasError, false, reason: result.error);
    guard.afterCall(
      name,
      args,
      ToolExecutionOutcomeView(
        jsonEncode(result.data),
        SessionToolOutcome.ok,
        browserGuard: result is BrowserGuardedCapabilityResult
            ? result.guardData
            : const {},
      ),
    );
    return result;
  }

  if (initialRead) await invoke('browser_snapshot', {});
  final name = engine.kind == 'form' ? 'browser_type' : 'browser_click';
  Map<String, Object?> args(int step) => {
    'ref': engine.trace != null
        ? (engine.trace!.first['nodes'] as List).firstWhere(
            (node) => node['name'] == 'Load more',
          )['ref']
        : engine.kind == 'form'
        ? 'e4'
        : 'e1',
    // Even a time-shaped form value is intentional input, not page noise.
    if (engine.kind == 'form') ...{
      'text': '12:04:${step.toString().padLeft(2, '0')}',
      'clear': true,
    },
  };
  for (var i = 0; i < 12; i++) {
    if (guard.beforeCall(name, args(i)).blocked) break;
    final result = await invoke(name, args(i));
    expect(
      result.data['progressed'],
      progressing,
      reason: '${engine.kind} action $i',
    );
    await invoke('browser_snapshot', {});
  }
  if (progressing) {
    expect(engine.actions, 12);
    expect(guard.beforeCall(name, args(12)).blocked, false);
  } else {
    expect(
      engine.actions,
      3,
      reason: 'Stop at the normal stall threshold, not 500 calls',
    );
    expect(guard.beforeCall(name, args(12)).blocked, true);
  }
}
