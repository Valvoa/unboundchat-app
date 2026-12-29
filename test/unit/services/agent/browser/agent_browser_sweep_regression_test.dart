// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_download.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../helpers/test_database.dart';

class _Engine extends Fake
    implements
        BrowserSessionEngine,
        BrowserDownloadSessionEngine,
        BrowserLiveNavigationEngine,
        BrowserAxSessionEngine {
  final candidates = <BrowserDownloadCandidate>[];
  final acknowledged = <String>[];
  final closed = <String>[];
  final events = StreamController<BrowserLiveNavigation>.broadcast(sync: true);
  BrowserActionCode code = BrowserActionCode.ok;
  int actions = 0;
  bool failAck = false;
  @override
  Stream<BrowserLiveNavigation> get liveNavigations => events.stream;
  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async => BrowserNavigationResult.completed(
    session: BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
    ),
  );
  @override
  Future<void> closeSession(String sessionId) async => closed.add(sessionId);
  @override
  Future<List<BrowserDownloadCandidate>> takeDownloads(String sessionId) async {
    final result = candidates.toList();
    candidates.clear();
    return result;
  }

  @override
  Future<void> acknowledgeDownload(String sessionId, String path) async {
    if (failAck) throw StateError('controlled acknowledgement failure');
    acknowledged.add(path);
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
    rev: 1,
    url: session.currentUrl!,
    title: 'Fixture',
    viewport: const BrowserAxViewport(
      width: 400,
      height: 800,
      dpr: 1,
      scrollX: 0,
      scrollY: 0,
      scrollHeight: 800,
    ),
    nodes: const [
      BrowserAxNode(
        ref: 'e1',
        role: 'button',
        name: 'Fixture',
        depth: 0,
        view: 'visible',
        actionable: true,
      ),
    ],
    frames: const [],
    scrollRoots: const [],
    text: 'Fixture',
    truncated: false,
    offset: 0,
  );
  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => const BrowserEffectClassification(
    effect: 'local',
    risk: 'low',
    method: 'get',
    host: 'example.com',
    name: 'Fixture',
    actionUrl: 'https://example.com/',
    enctype: '',
    fields: [],
    payloadFields: [],
  );
  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    actions++;
    return BrowserActionOutcome(
      code: code,
      beforeRev: 1,
      afterRev: 1,
      url: session.currentUrl!,
      navigated: false,
      changedRefs: const [],
    );
  }
}

const _first = BrowserDownloadCandidate(
  path: 'first',
  name: 'first.txt',
  bytes: 1,
);
const _second = BrowserDownloadCandidate(
  path: 'second',
  name: 'second.txt',
  bytes: 1,
);

void main() {
  test('hqtbz failed saver retains drained candidates for retry', () async {
    final engine = _Engine()..candidates.addAll([_first, _second]);
    addTearDown(engine.events.close);
    var fail = true;
    final calls = <String>[];
    final browser = AgentBrowserSessionService(
      engine: engine,
      saveDownload: (run, path, name, bytes, mime) async {
        calls.add(path);
        if (fail) throw StateError('controlled saver failure');
        return AgentBrowserDownloadedFile(
          fileId: calls.length,
          name: name,
          bytes: bytes,
        );
      },
    );
    addTearDown(browser.dispose);
    await browser.openUrl(runId: 1, url: 'https://example.com');
    await expectLater(browser.collectDownloadedFiles(1), throwsStateError);
    expect(engine.acknowledged, isEmpty);
    fail = false;
    expect(await browser.collectDownloadedFiles(1), hasLength(2));
    expect(calls, ['first', 'first', 'second']);
    expect(engine.acknowledged, ['first', 'second']);
    expect(await browser.collectDownloadedFiles(1), isEmpty);
  });

  for (final failure in ['second_save', 'ack', 'reject']) {
    test('hqtbz retry preserves receipts after $failure', () async {
      final engine = _Engine()
        ..candidates.addAll([
          if (failure == 'reject')
            const BrowserDownloadCandidate(
              path: 'rejected',
              name: 'large',
              bytes: 50 * 1024 * 1024 + 1,
            )
          else
            _first,
          _second,
        ])
        ..failAck = failure == 'ack';
      addTearDown(engine.events.close);
      var fail = true;
      final calls = <String>[];
      final browser = AgentBrowserSessionService(
        engine: engine,
        saveDownload: (run, path, name, bytes, mime) async {
          calls.add(path);
          if (failure == 'second_save' && path == 'second' && fail) {
            throw StateError('controlled second saver failure');
          }
          return AgentBrowserDownloadedFile(
            fileId: calls.length,
            name: name,
            bytes: bytes,
          );
        },
      );
      addTearDown(browser.dispose);
      await browser.openUrl(runId: 1, url: 'https://example.com');
      await expectLater(
        browser.collectDownloadedFiles(1),
        throwsA(
          failure == 'reject'
              ? isA<BrowserSessionException>()
              : isA<StateError>(),
        ),
      );
      fail = false;
      engine.failAck = false;
      final files = await browser.collectDownloadedFiles(1);
      expect(
        files.map((file) => file.name),
        failure == 'reject' ? ['second.txt'] : ['first.txt', 'second.txt'],
      );
      expect(
        calls.where((path) => path == 'first'),
        hasLength(failure == 'reject' ? 0 : 1),
      );
      expect(await browser.collectDownloadedFiles(1), isEmpty);
    });
  }

  for (final (code, importTimeout) in [
    for (final code in [BrowserActionCode.ok, BrowserActionCode.timeout])
      for (final timeout in [false, true]) (code, timeout),
  ]) {
    test(
      'i4wgj preserves action $code after download failure timeout=$importTimeout',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(query: 'fixture', title: 'fixture');
        final engine = _Engine()..code = code;
        addTearDown(engine.events.close);
        final browser = AgentBrowserSessionService(
          engine: engine,
          saveDownload: (a, b, c, d, e) async => throw (importTimeout
              ? const BrowserSessionException.timedOut()
              : StateError('private sentinel')),
        );
        addTearDown(browser.dispose);
        final opened = await browser.openUrl(
          runId: run.id,
          url: 'https://example.com',
        );
        engine.candidates.add(_first);
        final lines = <String>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          lines.add('$event $data');
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final result =
            await AgentBrowserV2Capability(
              'agent_browser_click',
              browser,
              runs,
              AgentPermissionService(runs),
            ).execute(
              AgentCapabilityCall(
                run: run,
                name: 'agent_browser_click',
                arguments: {'session_id': opened.sessionId, 'ref': 'e1'},
                executionScope: AgentCapabilityExecutionScope(
                  runtimeTier: AgentCapabilityTier.agent,
                  advertisedCapabilityNames: {'agent_browser_click'},
                ),
              ),
            );
        expect(engine.actions, 1);
        expect(
          code == BrowserActionCode.ok
              ? (result.data['outcome'] as Map)['code']
              : result.data['code'],
          code == BrowserActionCode.ok ? 'OK' : 'TIMEOUT',
        );
        expect(
          result.data['status'],
          code == BrowserActionCode.ok ? 'acted' : 'unknown',
        );
        if (code == BrowserActionCode.timeout) {
          expect(result.data['outcome_unknown'], true);
          expect(result.data['timed_out'], true);
        }
        expect(result.data['download_error'], isA<Map>());
        if (code == BrowserActionCode.ok) {
          expect(result, isA<BrowserGuardedCapabilityResult>());
          expect(
            (result as BrowserGuardedCapabilityResult).targetIdentities,
            isNotEmpty,
          );
        }
        expect(engine.acknowledged, isEmpty);
        expect(lines.join(), contains('download_import'));
        expect(
          lines.join(),
          contains(
            importTimeout
                ? 'agent.browser_observation.timed_out'
                : 'agent.browser_observation.degraded',
          ),
        );
        expect(
          lines.join(),
          contains(
            importTimeout
                ? 'agent_browser_timed_out'
                : 'bounded_operation_failed',
          ),
        );
        expect(lines.join(), isNot(contains('private sentinel')));
      },
    );
  }

  test(
    'z5e0w reattaching does not invent input for the watched bound',
    () async {
      var now = DateTime.utc(2026);
      final engine = _Engine();
      addTearDown(engine.events.close);
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
      );
      addTearDown(browser.dispose);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'fixture');
      await browser.closeRunSessionsBounded(1);
      var viewer = browser.watchLive(first.sessionId).listen((_) {});
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(minutes: 59));
      await viewer.cancel();
      viewer = browser.watchLive(first.sessionId).listen((_) {});
      addTearDown(viewer.cancel);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(minutes: 1));
      await browser.openUrl(runId: 2, url: 'https://example.org');
      expect(engine.closed, contains(first.sessionId));
    },
  );

  test(
    'z5e0w passive navigation cannot renew detached takeover grace',
    () async {
      var now = DateTime.utc(2026);
      final engine = _Engine();
      addTearDown(engine.events.close);
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
      );
      addTearDown(browser.dispose);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'fixture');
      final viewer = browser.watchLive(first.sessionId).listen((_) {});
      await Future<void>.delayed(Duration.zero);
      await browser.closeRunSessionsBounded(1);
      now = now.add(const Duration(minutes: 40));
      await viewer.cancel();
      now = now.add(const Duration(minutes: 9));
      engine.events.add(
        BrowserLiveNavigation(
          sessionId: first.sessionId,
          url: Uri.parse('https://example.com/redirect'),
          title: 'Fixture',
          canGoBack: false,
          canGoForward: false,
        ),
      );
      expect(browser.liveStateFor(1)?.url?.path, '/redirect');
      now = now.add(const Duration(minutes: 1));
      await browser.openUrl(runId: 2, url: 'https://example.org');
      expect(engine.closed, contains(first.sessionId));
    },
  );
}
