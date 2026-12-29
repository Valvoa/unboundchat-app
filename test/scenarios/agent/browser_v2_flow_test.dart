// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';

import '../../helpers/test_database.dart';

class _PageEngine extends Fake
    implements BrowserSessionEngine, BrowserAxSessionEngine {
  _PageEngine({this.outcome = BrowserActionCode.ok});
  final BrowserActionCode outcome;
  String date = 'Monday';
  String? sessionId;
  Uri? url;
  int clickCount = 0;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    this.sessionId = sessionId;
    this.url = url;
    return BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
      ),
    );
  }

  @override
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
  }) async => BrowserAxSnapshot(
    sessionId: session.id,
    doc: 'a' * 32,
    rev: clickCount + 1,
    url: url!,
    title: 'Appointment form',
    viewport: const BrowserAxViewport(
      width: 412,
      height: 915,
      dpr: 2,
      scrollX: 0,
      scrollY: 0,
      scrollHeight: 1200,
    ),
    nodes: const [
      BrowserAxNode(
        ref: 'e1',
        role: 'button',
        name: 'Book appointment',
        depth: 0,
        view: 'visible',
        actionable: true,
      ),
    ],
    frames: const [],
    scrollRoots: const [],
    text: '- main\n  - button "Book appointment" [ref=e1]',
    truncated: false,
    offset: 0,
  );

  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => BrowserEffectClassification(
    effect: 'transmit',
    risk: 'high',
    method: 'post',
    host: 'example.test',
    name: 'Book appointment',
    actionUrl: 'https://example.test/book',
    enctype: 'application/x-www-form-urlencoded',
    fields: [
      {'name': 'date', 'label': 'Date', 'value': date},
    ],
    payloadFields: [
      ['date', date],
    ],
  );

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    clickCount++;
    return BrowserActionOutcome(
      code: outcome,
      beforeRev: clickCount,
      afterRev: clickCount + 1,
      url: url!,
      navigated: false,
      changedRefs: const [],
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {}
}

void main() {
  for (final scenario in ['completed', 'unknown', 'changed_payload']) {
    test(
      'v2 browser approval dispatch and replay protection: $scenario',
      () async {
        final database = createTestDatabase();
        final runs = AgentRunRepository(database);
        final permissions = AgentPermissionService(runs);
        final engine = _PageEngine(
          outcome: scenario == 'unknown'
              ? BrowserActionCode.timeout
              : BrowserActionCode.ok,
        );
        final browser = AgentBrowserSessionService(engine: engine);
        addTearDown(() async {
          await browser.dispose();
          await database.close();
        });
        final kernel = AgentCapabilityKernel(
          [
            for (final name in browserV2ToolNames)
              AgentBrowserV2Capability(name, browser, runs, permissions),
          ],
          runRepository: runs,
          permissionService: permissions,
        );
        final run = await runs.createRun(
          query: 'book a test appointment',
          title: 'Browser v2 scenario',
        );
        for (final category in [
          AgentPermissionCategory.browserInspect,
          AgentPermissionCategory.browserInteract,
          AgentPermissionCategory.browserSubmit,
          AgentPermissionCategory.urlFetch,
        ]) {
          await permissions.allowOnceForRun(runId: run.id, category: category);
        }

        AgentCapabilityCall call(String name, Map<String, dynamic> arguments) =>
            AgentCapabilityCall(
              run: run,
              name: name,
              arguments: arguments,
              executionScope: AgentCapabilityExecutionScope(
                runtimeTier: AgentCapabilityTier.agent,
                advertisedCapabilityNames: {name},
              ),
              trustedUrlFetchHosts: const {'example.test'},
            );

        final opened = await kernel.execute(
          call('agent_browser_open', {'url': 'https://example.test/book'}),
        );
        expect(opened.hasError, isFalse, reason: opened.error);
        expect(opened.data['text'], contains('Book appointment'));
        final sessionId = opened.data['session_id'] as String;

        final pending = await kernel.execute(
          call('agent_browser_click', {'session_id': sessionId, 'ref': 'e1'}),
        );
        expect(pending.data['status'], 'pending_confirmation');
        expect(engine.clickCount, 0);
        final draftId = pending.data['draft_id'] as String;
        final token = pending.data['confirmation_token'] as String;
        await runs.confirmExternalActionDraft(
          runId: run.id,
          draftId: draftId,
          confirmationToken: token,
        );

        if (scenario == 'changed_payload') engine.date = 'Tuesday';
        final acted = await kernel.execute(
          call('agent_browser_click', {
            'session_id': sessionId,
            'ref': 'e1',
            'draft_id': draftId,
            'confirmation_token': token,
          }),
        );
        if (scenario == 'completed') {
          expect(acted.hasError, isFalse, reason: acted.error);
          expect(acted.data['status'], 'acted');
          expect(acted.data['host'], 'example.test');
          expect(engine.clickCount, 1);
          final clickSteps = (await runs.getSteps(
            run.id,
          )).where((step) => step.capability == 'agent_browser_click').toList();
          final audit =
              jsonDecode(clickSteps.last.outputJson!) as Map<String, dynamic>;
          final fields = audit['safeResultFields'] as Map<String, dynamic>;
          expect(fields['host'], 'example.test');
          expect(fields['path'], '/book');
          expect(fields['action_type'], 'click');
        } else if (scenario == 'unknown') {
          expect(acted.hasError, true);
          expect(acted.data['code'], 'TIMEOUT');
          expect(acted.data['timed_out'], true);
          expect(engine.clickCount, 1);
        } else {
          expect(acted.data['error_type'], 'browser_submit_payload_changed');
          expect(engine.clickCount, 0);
        }
        final beforeReplay = engine.clickCount;
        final replay = await kernel.execute(
          call('agent_browser_click', {
            'session_id': sessionId,
            'ref': 'e1',
            'draft_id': draftId,
            'confirmation_token': token,
          }),
        );
        expect(replay.hasError, true);
        expect(
          engine.clickCount,
          beforeReplay,
          reason: 'A completed, unknown or changed action may not be replayed',
        );
      },
    );
  }
}
