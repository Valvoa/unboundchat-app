// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';

import '../../../../helpers/test_database.dart';

// These cases use real capabilities and page facts, never progressed:true.
const _matrix = <(String, bool)>[
  ('C1 long scroll same args', true),
  ('C2 load-more same ref', true),
  ('C3 SPA Next plus scroll', true),
  ('C4 PageDown x10', true),
  ('P7 text-row pagination', true),
  ('grid pagination identical View buttons', true),
  ('capped 3000-node feed scrollHeight only', true),
  ('stable-page toggle', false),
  ('re-created panels fresh refs', false),
  ('fragment toggle', false),
  ('cached back-forward', false),
  ('reload back-forward fresh doc', false),
  ('tab ping-pong', false),
  ('repeated draft requests', false),
  ('one-pixel scroll jitter with toggle', false),
];

class _Page extends BrowserAxSnapshot {
  _Page({
    required super.sessionId,
    required super.doc,
    required super.rev,
    required super.url,
    required super.nodes,
    required super.viewport,
    required super.scrollRoots,
    required super.text,
    required super.offset,
    required super.truncated,
    this.innerY = 0,
    this.tab = 'a',
    required this.movingRoot,
  }) : super(title: 'Catalog', frames: const []);

  final int innerY;
  final String tab;
  final String movingRoot;

  @override
  Map<String, Object?> toToolJson() => {
    ...super.toToolJson(),
    'tab_id': tab,
    // Matches Lane 1's capped-page seam. Kept nodes remain the fallback.
    'contentSignal': null,
    'scroll_state': [
      for (final ref in scrollRoots)
        {
          'ref': ref,
          'scrollTop': ref == movingRoot ? innerY : 0,
          'scrollHeight': 50000,
        },
    ],
  };
}

class _Engine extends Fake
    implements BrowserSessionEngine, BrowserAxSessionEngine {
  _Engine(this.kind);
  final String kind;
  final _random = Random(601);
  late String sid;
  late int runId;
  var step = 0, panel = 0, generation = 0, y = 0, innerY = 0;
  var height = 1200;
  var _doc = '';
  var _suffix = '';
  bool deltaOnly = true;
  bool reverseOrder = false;
  String? noiseRole;
  final _cachedTokens = <int, (String, String)>{};
  final sinceRequests = <int?>[];

  void render({bool load = false}) {
    generation++;
    if (load || _doc.isEmpty) {
      _doc = List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
    }
    _suffix = base64Url
        .encode(List.generate(16, (_) => _random.nextInt(256)))
        .replaceAll('=', '');
  }

  bool get fresh => kind.contains('fresh') || kind.contains('re-created');
  String ref(int i) => 'e${i}_$_suffix';
  String get button => ref(1);
  Uri get url => Uri.parse(
    'https://example.com/${kind.contains('back-forward')
        ? panel == 0
              ? 'list'
              : 'item/7'
        : 'catalog'}${kind == 'fragment toggle'
        ? panel == 0
              ? '#a'
              : '#b'
        : ''}',
  );
  BrowserAxNode node(
    int i,
    String role,
    String name, {
    bool action = false,
    String? parent,
    int depth = 0,
  }) => BrowserAxNode(
    ref: ref(i),
    role: role,
    name: name,
    depth: depth,
    view: 'visible',
    actionable: action,
    parent: parent,
  );

  _Page page({
    int offset = 0,
    bool delta = false,
    bool interactiveOnly = false,
    String? scopeRef,
    int maxChars = 12000,
  }) {
    final growing = kind == 'C2 load-more same ref';
    final paged = kind.contains('pagination') || kind.contains('SPA Next');
    final capped = kind.startsWith('capped');
    final rows = capped
        ? 2997
        : growing
        ? 10 + step
        : 10;
    final all = <BrowserAxNode>[
      node(1, 'button', 'Next', action: true),
      node(2, 'region', 'Results'),
      node(3, 'region', 'Other'),
      for (var r = 0; r < rows; r++) ...[
        node(
          4 + r * 2,
          noiseRole ?? 'row',
          noiseRole != null
              ? 'Tick $step'
              : paged
              ? 'Order ${step * 10 + r}'
              : growing || capped
              ? 'Result $r'
              : 'Panel $panel row $r',
          parent: ref(2),
          depth: 1,
        ),
        if (kind.startsWith('grid'))
          node(
            5 + r * 2,
            'button',
            'View',
            action: true,
            parent: ref(4 + r * 2),
            depth: 2,
          ),
      ],
    ].take(3000).toList();
    final byRef = {for (final n in all) n.ref: n};
    bool inScope(BrowserAxNode n) {
      for (var cur = n, i = 0; i < 100; i++) {
        if (cur.ref == scopeRef) return true;
        final p = byRef[cur.parent];
        if (p == null) break;
        cur = p;
      }
      return false;
    }

    var kept = all
        .where(
          (n) =>
              (scopeRef == null || inScope(n)) &&
              (!interactiveOnly || n.actionable),
        )
        .toList();
    // Delta/continuation pages deliberately contain only the new chunk.
    if (delta || offset > 0) kept = kept.skip(delta ? 3 : offset).toList();
    final retained = {for (final n in kept) n.ref};
    String? parentOf(BrowserAxNode n) {
      var parent = n.parent;
      for (var i = 0; parent != null && i < 100; i++) {
        if (retained.contains(parent)) return parent;
        parent = byRef[parent]?.parent;
      }
      return null;
    }

    int depthOf(BrowserAxNode n) {
      var depth = 0;
      var parent = parentOf(n);
      while (parent != null && depth < 100) {
        depth++;
        parent = parentOf(byRef[parent]!);
      }
      return depth;
    }

    kept = [
      for (final n in kept)
        BrowserAxNode(
          ref: n.ref,
          role: n.role,
          name: n.name,
          parent: parentOf(n),
          depth: depthOf(n),
          view: n.view,
          actionable: n.actionable,
          disabled: n.disabled,
          value: n.value,
          checked: n.checked,
        ),
    ];
    if (reverseOrder) kept = kept.reversed.toList();
    var text = kept.map((n) => '${n.role} ${n.name} [ref=${n.ref}]').join('\n');
    if (text.length > maxChars) text = text.substring(0, maxChars);
    return _Page(
      sessionId: sid,
      doc: _doc,
      rev: generation + step + 1,
      url: url,
      nodes: kept,
      viewport: BrowserAxViewport(
        width: 400,
        height: 900,
        dpr: 2,
        scrollX: 0,
        scrollY: y.toDouble(),
        scrollHeight: height.toDouble(),
      ),
      scrollRoots: (reverseOrder ? [ref(3), ref(2)] : [ref(2), ref(3)])
          .where((ref) => scopeRef == null || inScope(byRef[ref]!))
          .toList(),
      text: text,
      offset: offset,
      truncated: capped,
      innerY: innerY,
      movingRoot: ref(2),
      tab: kind == 'tab ping-pong' ? '$panel' : 'a',
    );
  }

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    sid = sessionId;
    this.runId = runId;
    render(load: true);
    _cachedTokens[panel] = (_doc, _suffix);
    return navigation();
  }

  BrowserNavigationResult navigation() => BrowserNavigationResult.completed(
    session: BrowserSession.create(id: sid, runId: runId, currentUrl: url),
  );
  void advance() {
    step++;
    if (kind == 'C1 long scroll same args' || kind == 'C4 PageDown x10') {
      y += 500;
    }
    if (kind == 'C3 SPA Next plus scroll') innerY += 500;
    if (kind.startsWith('capped')) height += 500;
    if (!_matrix.firstWhere((row) => row.$1 == kind).$2) panel = 1 - panel;
    if (fresh) render(load: kind.contains('doc'));
    if (kind == 'cached back-forward') {
      final cached = _cachedTokens[panel];
      if (cached == null) {
        render(load: true);
        _cachedTokens[panel] = (_doc, _suffix);
      } else {
        _doc = cached.$1;
        _suffix = cached.$2;
      }
    }
  }

  @override
  Future<BrowserNavigationResult> goBack(BrowserSession session) async {
    advance();
    return navigation();
  }

  @override
  Future<BrowserNavigationResult> goForward(BrowserSession session) =>
      goBack(session);
  @override
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
  }) async {
    sinceRequests.add(sinceRev);
    return page(
      offset: offset,
      delta: sinceRev != null && deltaOnly,
      interactiveOnly: interactiveOnly,
      scopeRef: scopeRef,
      maxChars: maxChars,
    );
  }

  @override
  Future<Map<String, Object?>> extract(
    BrowserSession session, {
    String? scopeRef,
    int maxChars = 20000,
  }) async => {
    'url': url.toString(),
    'text': page(scopeRef: scopeRef, maxChars: maxChars).text,
    'truncated': kind.startsWith('capped'),
  };

  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => BrowserEffectClassification(
    effect: kind == 'repeated draft requests' ? 'transmit' : 'local',
    risk: kind == 'repeated draft requests' ? 'high' : 'low',
    method: kind == 'repeated draft requests' ? 'post' : 'get',
    host: 'example.com',
    name: 'Next',
    actionUrl: 'https://example.com/send',
    enctype: '',
    fields: const [],
    payloadFields: const [],
  );
  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    if (kind == 'one-pixel scroll jitter with toggle' &&
        request.action == 'scroll') {
      y += 1;
    } else {
      advance();
    }
    return BrowserActionOutcome(
      code: BrowserActionCode.ok,
      beforeRev: step + 1,
      afterRev: step + 2,
      url: url,
      navigated: false,
      changedRefs: const [],
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {}
}

void main() {
  test('round6 fake honors filtering and the node cap', () async {
    final engine = _Engine('grid pagination identical View buttons');
    await engine.openUrl(
      sessionId: 's',
      runId: 1,
      url: Uri.parse('https://example.com/catalog'),
    );
    final interactive = engine.page(interactiveOnly: true);
    expect(interactive.nodes, hasLength(11));
    expect(interactive.nodes.every((n) => n.actionable), true);
    expect(
      interactive.nodes.every((n) => n.parent == null && n.depth == 0),
      true,
    );
    final scoped = engine.page(scopeRef: engine.ref(2));
    expect(scoped.nodes, hasLength(21));
    expect(scoped.nodes.any((n) => n.ref == engine.button), false);
    expect(scoped.scrollRoots, [engine.ref(2)]);
    final capped = _Engine('capped 3000-node feed scrollHeight only');
    await capped.openUrl(
      sessionId: 's',
      runId: 1,
      url: Uri.parse('https://example.com/catalog'),
    );
    final page = capped.page();
    expect(page.nodes, hasLength(3000));
    expect(page.toToolJson()['contentSignal'], null);
    expect(page.truncated, true);
  });

  for (final row in _matrix) {
    test('round6 matrix ${row.$1}', () async {
      final db = createTestDatabase();
      final repo = AgentRunRepository(db);
      final permissions = AgentPermissionService(repo);
      final engine = _Engine(row.$1);
      final service = AgentBrowserSessionService(engine: engine);
      addTearDown(() async {
        await service.dispose();
        await db.close();
      });
      final run = await repo.createRun(query: 'Browse', title: 'Browse');
      final opened = await service.openUrl(
        runId: run.id,
        url: 'https://example.com/catalog',
      );
      expect(opened.isSuccess, true);
      await permissions.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.browserSubmit,
      );
      final guard = ToolCallGuardrailController(hardStopEnabled: true);
      Future<AgentCapabilityResult> invoke(
        String name,
        Map<String, Object?> args,
      ) => AgentBrowserV2Capability(name, service, repo, permissions).execute(
        AgentCapabilityCall(
          run: run,
          name: name,
          arguments: {'session_id': opened.sessionId, ...args},
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: {name},
          ),
        ),
      );
      var readCount = 0;
      Future<void> read() async {
        final full = !row.$2 && (readCount++).isOdd;
        final r = await invoke(
          full ? 'agent_browser_extract' : 'agent_browser_snapshot',
          {},
        );
        expect(r.hasError, false, reason: r.error);
        guard.afterCall(
          'browser_snapshot',
          full ? {'full': true} : {},
          ToolExecutionOutcomeView(
            jsonEncode(r.data),
            SessionToolOutcome.ok,
            browserGuard: r is BrowserGuardedCapabilityResult
                ? r.guardData
                : const {},
          ),
        );
      }

      await read();
      var executed = 0, refused = 0;
      int? haltAt;
      final total = row.$1 == 'C4 PageDown x10'
          ? 10
          : row.$2
          ? 40
          : 300;
      for (var i = 0; i < total; i++) {
        if (row.$1 == 'one-pixel scroll jitter with toggle') {
          final jitter = {'direction': 'down', 'amount': 1};
          if (!guard.beforeCall('browser_scroll', jitter).blocked) {
            final scroll = await invoke('agent_browser_scroll', jitter);
            expect(scroll.hasError, false);
            guard.afterCall(
              'browser_scroll',
              jitter,
              ToolExecutionOutcomeView(
                jsonEncode(scroll.data),
                SessionToolOutcome.ok,
                browserGuard: scroll is BrowserGuardedCapabilityResult
                    ? scroll.guardData
                    : const {},
              ),
            );
          }
        }
        final history = row.$1.contains('back-forward');
        final tabs = row.$1 == 'tab ping-pong';
        final name = history
            ? i.isEven
                  ? 'browser_back'
                  : 'browser_forward'
            : tabs
            ? 'browser_tab_switch'
            : row.$1.startsWith('C1')
            ? 'browser_scroll'
            : row.$1.startsWith('C4')
            ? 'browser_press'
            : 'browser_click';
        final args = <String, Object?>{
          if (name == 'browser_click') 'ref': engine.button,
          if (name == 'browser_scroll') ...{'direction': 'down', 'amount': 500},
          if (name == 'browser_press') 'key': 'PageDown',
          if (tabs) 'tab_id': i.isEven ? '1' : '0',
        };
        if (guard.beforeCall(name, args).blocked) {
          refused++;
          if (guard.halted) haltAt ??= i;
          // Keep trying the refused identity to prove hard Stop also trips.
          continue;
        }
        final kernelName = history || tabs
            ? 'agent_browser_navigate'
            : 'agent_$name';
        // Tabs are supplied by Lane 5. Exercise the service's page-state seam
        // with real navigation + real snapshots rather than forge a digest.
        final r = await invoke(
          kernelName,
          history || tabs ? {'direction': i.isEven ? 'back' : 'forward'} : args,
        );
        expect(r.hasError, false, reason: r.error);
        executed++;
        final after = guard.afterCall(
          name,
          args,
          ToolExecutionOutcomeView(
            jsonEncode(r.data),
            SessionToolOutcome.ok,
            browserGuard: r is BrowserGuardedCapabilityResult
                ? r.guardData
                : const {},
          ),
        );
        if (row.$2) {
          expect(after.notice ?? '', isNot(contains('same effect')));
        }
        await read();
      }
      if (row.$2) {
        expect(refused, 0, reason: '${row.$1}: $executed ran');
        expect(executed, total);
        expect(guard.halted, false);
      } else {
        expect(refused, greaterThan(0), reason: '${row.$1}: all $executed ran');
        expect(executed, lessThan(30));
        expect(guard.halted, true);
        expect(haltAt, lessThan(40));
      }
    });
  }
  for (final args in <Map<String, Object?>>[
    {'offset': 1},
    {'since_rev': 1},
  ]) {
    test('round6 continuation has no state digest $args', () async {
      final db = createTestDatabase();
      final repo = AgentRunRepository(db);
      final engine = _Engine('P7 text-row pagination');
      final service = AgentBrowserSessionService(engine: engine);
      addTearDown(() async {
        await service.dispose();
        await db.close();
      });
      final run = await repo.createRun(query: 'Read', title: 'Read');
      final opened = await service.openUrl(
        runId: run.id,
        url: 'https://example.com/catalog',
      );
      final r =
          await AgentBrowserV2Capability(
            'agent_browser_snapshot',
            service,
            repo,
            AgentPermissionService(repo),
          ).execute(
            AgentCapabilityCall(
              run: run,
              name: 'agent_browser_snapshot',
              arguments: {'session_id': opened.sessionId, ...args},
              executionScope: AgentCapabilityExecutionScope(
                runtimeTier: AgentCapabilityTier.agent,
                advertisedCapabilityNames: {'agent_browser_snapshot'},
              ),
            ),
          );
      expect(r.hasError, false);
      expect(r.data.containsKey('state_digest'), false);
    });
  }
  for (final fact in ['order', 'since', 'status', 'timer', 'marquee', 'log']) {
    test('round6 full action hash uses $fact correctly', () async {
      final db = createTestDatabase();
      final repo = AgentRunRepository(db);
      final engine = _Engine('stable-page toggle');
      final service = AgentBrowserSessionService(engine: engine);
      addTearDown(() async {
        await service.dispose();
        await db.close();
      });
      final run = await repo.createRun(query: 'Read', title: 'Read');
      final opened = await service.openUrl(
        runId: run.id,
        url: 'https://example.com/catalog',
      );
      Future<AgentCapabilityResult> snap() =>
          AgentBrowserV2Capability(
            'agent_browser_snapshot',
            service,
            repo,
            AgentPermissionService(repo),
          ).execute(
            AgentCapabilityCall(
              run: run,
              name: 'agent_browser_snapshot',
              arguments: {'session_id': opened.sessionId},
              executionScope: AgentCapabilityExecutionScope(
                runtimeTier: AgentCapabilityTier.agent,
                advertisedCapabilityNames: {'agent_browser_snapshot'},
              ),
            ),
          );
      if (fact == 'order') engine.innerY = 400;
      engine.noiseRole =
          const {'status', 'timer', 'marquee', 'log'}.contains(fact)
          ? fact
          : null;
      final a = await snap();
      if (fact == 'order') {
        engine.reverseOrder = true;
        engine.render(load: true);
      } else if (engine.noiseRole != null) {
        engine.step++;
      }
      final b = await snap();
      expect(a.data['state_digest'], b.data['state_digest']);
      final r =
          await AgentBrowserV2Capability(
            'agent_browser_click',
            service,
            repo,
            AgentPermissionService(repo),
          ).execute(
            AgentCapabilityCall(
              run: run,
              name: 'agent_browser_click',
              arguments: {'session_id': opened.sessionId, 'ref': engine.button},
              executionScope: AgentCapabilityExecutionScope(
                runtimeTier: AgentCapabilityTier.agent,
                advertisedCapabilityNames: {'agent_browser_click'},
              ),
            ),
          );
      expect(r.hasError, false);
      expect(engine.sinceRequests, everyElement(isNull));
    });
  }
}
