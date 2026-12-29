// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_download.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_tab.dart';
import '../../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_visited_site_store.dart';

class _Engine extends Fake
    implements
        BrowserSessionEngine,
        BrowserAxSessionEngine,
        BrowserTabsSessionEngine,
        BrowserLiveSessionEngine,
        BrowserActiveTabLiveEngine,
        BrowserLiveNavigationEngine,
        BrowserDownloadSessionEngine,
        BrowserProfileSessionEngine,
        BrowserTakeoverSessionEngine {
  final takeoverChanges = <(String, bool)>[];
  @override
  void setUserTakeover(String sessionId, bool active) =>
      takeoverChanges.add((sessionId, active));
  int actions = 0;
  int captures = 0;
  int dialogReads = 0;
  String? lostSession;
  int wiped = 0;
  Object tabIdentity = Object();
  Completer<BrowserLiveTabSelection>? selectionGate;
  BrowserLiveTabSelection? selection;
  Completer<Uint8List?>? captureGate;
  Completer<void>? captureStarted;
  @override
  BrowserLiveTabSelection? currentLiveTabSelection(String sessionId) =>
      selection;

  @override
  Object activeLiveTabIdentity(String sessionId) => tabIdentity;

  @override
  Future<BrowserLiveTabSelection> selectLiveTab(
    String sessionId,
    String tabId,
  ) async {
    tabIdentity = Object();
    selection = BrowserLiveTabSelection(
      BrowserSession.create(
        id: sessionId,
        runId: 1,
        currentUrl: Uri.parse('https://child.example/page?private=secret'),
      ),
      tabIdentity,
      title: 'Child title',
      loading: true,
    );
    return selectionGate?.future ?? Future.value(selection);
  }

  final downloads = <BrowserDownloadCandidate>[];
  final acknowledged = <String>[];
  final forgotten = <String>[];
  Set<String> domains = {'example.com'};
  final navigations = <String>[];
  final navigationEvents = StreamController<BrowserLiveNavigation>.broadcast();

  @override
  Stream<BrowserLiveNavigation> get liveNavigations => navigationEvents.stream;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    navigations.add('open:${url.host}');
    return BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
      ),
    );
  }

  @override
  Future<BrowserNavigationResult> goBack(BrowserSession session) async {
    navigations.add('back');
    return BrowserNavigationResult.completed(
      session: session.copyWith(
        currentUrl: Uri.parse('https://example.com/previous'),
        canGoForward: true,
      ),
    );
  }

  @override
  Future<BrowserNavigationResult> reload(BrowserSession session) async {
    navigations.add('reload');
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    actions++;
    return BrowserActionOutcome(
      code: BrowserActionCode.ok,
      beforeRev: 1,
      afterRev: 2,
      url: session.currentUrl!,
      navigated: false,
      changedRefs: const [],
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
    rev: 1,
    url: session.currentUrl!,
    title: 'Fresh page',
    viewport: const BrowserAxViewport(
      width: 480,
      height: 320,
      dpr: 1,
      scrollX: 0,
      scrollY: 0,
      scrollHeight: 320,
    ),
    nodes: const [],
    frames: const [],
    scrollRoots: const [],
    text: 'Fresh page',
    truncated: false,
    offset: 0,
  );

  @override
  Future<Map<String, Object?>> pendingDialog(BrowserSession session) async {
    dialogReads++;
    if (lostSession != null) {
      throw BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: lostSession!,
      );
    }
    return dialogState;
  }

  Map<String, Object?> dialogState = {'pending': false};
  final answers = <(String, String, String, bool, String?)>[];
  Object? answerError;

  @override
  Future<bool> answerTabDialog(
    BrowserSession session, {
    required String tabId,
    required String pageId,
    required String dialogId,
    required bool accept,
    String? promptText,
  }) async {
    answers.add((tabId, pageId, dialogId, accept, promptText));
    if (answerError != null) throw answerError!;
    return true;
  }

  @override
  Future<Uint8List?> captureLiveThumbnail(
    String sessionId, {
    bool force = false,
  }) async {
    captures++;
    if (captureGate case final gate?) {
      if (captureStarted?.isCompleted == false) captureStarted!.complete();
      return gate.future;
    }
    return Uint8List.fromList([255, 216, 255]);
  }

  @override
  Widget? buildLiveView(String sessionId) => null;

  @override
  Future<List<BrowserDownloadCandidate>> takeDownloads(String sessionId) async {
    final result = List<BrowserDownloadCandidate>.of(downloads);
    downloads.clear();
    return result;
  }

  @override
  Future<void> acknowledgeDownload(String sessionId, String path) async {
    acknowledged.add(path);
  }

  @override
  Future<Set<String>> cookieDomains(Iterable<String> visitedHosts) async =>
      domains;

  @override
  Future<void> forgetSiteCookies(
    String domain,
    Iterable<String> visitedHosts,
  ) async {
    forgotten.add(domain);
    domains.remove(domain);
  }

  @override
  Future<void> forgetAllData() async {
    wiped++;
    domains.clear();
  }

  @override
  Future<void> closeSession(String sessionId) async {}
}

class _Sites implements BrowserVisitedSiteStore {
  final values = <String>[];

  @override
  Future<List<String>> hosts() async => List.of(values);

  @override
  Future<void> remember(String host) async {
    values.remove(host);
    values.insert(0, host);
  }

  @override
  Future<void> forget(String domain) async {
    values.removeWhere((host) => host == domain || host.endsWith('.$domain'));
  }

  @override
  Future<void> forgetAll() async => values.clear();
}

void main() {
  late _Engine engine;
  late _Sites sites;
  late AgentBrowserSessionService service;
  late String sessionId;
  late DateTime clock;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    engine = _Engine();
    sites = _Sites();
    clock = DateTime.utc(2026, 9, 27);
    service = AgentBrowserSessionService(
      engine: engine,
      now: () => clock,
      visitedSites: sites,
      saveDownload: (runId, path, name, bytes, mimeType) async =>
          AgentBrowserDownloadedFile(fileId: 7, name: name, bytes: bytes),
    );
    sessionId = (await service.openUrl(
      runId: 1,
      url: 'https://example.com/page?private=query',
    )).sessionId;
  });

  tearDown(() async => service.dispose());

  test(
    'unwatched navigation preview does not inspect native dialogs',
    () async {
      await Future<void>.delayed(Duration.zero);
      expect(engine.captures, greaterThan(0));
      expect(engine.dialogReads, 0);
    },
  );

  test(
    'takeover publishes full local dialog and answers exact native IDs',
    () async {
      await Future<void>.delayed(Duration.zero);
      final message = 'private-page-message' * 100;
      engine.dialogState = {
        'pending': true,
        'dialog_id': 'dialog-1',
        'tab_id': 'tab-1',
        'page_id': 'page-1',
        'type': 'prompt',
        'message': message,
        'defaultValue': 'private-default',
        'origin': 'https://user:password@example.com:8443/private?secret=query',
      };
      clock = clock.add(const Duration(seconds: 1));
      final subscription = service.watchLive(sessionId).listen((_) {});
      await Future<void>.delayed(Duration.zero);
      final pending = service.liveDialog(sessionId)!;
      expect(pending.message, message);
      expect(pending.defaultValue, 'private-default');
      expect(pending.origin, 'https://example.com:8443');
      expect(await service.answerLiveDialog(pending, accept: true), false);
      expect(engine.answers, isEmpty, reason: 'agent owns page');
      await service.requestTakeover(sessionId, 'user');
      expect(
        await service.answerLiveDialog(
          pending,
          accept: true,
          text: 'private-answer',
        ),
        true,
      );
      expect(engine.answers, [
        ('tab-1', 'page-1', 'dialog-1', true, 'private-answer'),
      ]);
      expect(service.liveDialog(sessionId), isNull);
      expect(await service.answerLiveDialog(pending, accept: true), false);
      await subscription.cancel();
    },
  );

  for (final error in [
    const BrowserTabException(BrowserTabFault.staleDialog),
    const BrowserSessionException(
      status: BrowserNavigationStatus.blocked,
      errorType: 'browser_dialog_changed',
    ),
  ]) {
    test(
      'native stale dialog $error returns false and logs its reason',
      () async {
        await Future<void>.delayed(Duration.zero);
        final logs = captureServiceFailureLogs();
        engine.dialogState = {
          'pending': true,
          'dialog_id': 'dialog-1',
          'tab_id': 'tab-1',
          'page_id': 'page-1',
          'type': 'confirm',
        };
        engine.answerError = error;
        clock = clock.add(const Duration(seconds: 1));
        final subscription = service.watchLive(sessionId).listen((_) {});
        await Future<void>.delayed(Duration.zero);
        await service.requestTakeover(sessionId, 'user');
        expect(
          await service.answerLiveDialog(
            service.liveDialog(sessionId)!,
            accept: false,
          ),
          false,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_native_call.cancelled'),
              contains('errorCode='),
              contains('errorRuntimeType='),
            ),
          ),
        );
        await subscription.cancel();
      },
    );
  }

  for (final reason in [
    'browser_session_not_found',
    'browser_session_closed',
  ]) {
    test('lost session $reason stops previews and closes the stream', () async {
      await Future<void>.delayed(Duration.zero);
      clock = clock.add(const Duration(seconds: 1));
      engine.lostSession = reason;
      final errors = <Object>[];
      var done = false;
      final subscription = service
          .watchLive(sessionId)
          .listen((_) {}, onError: errors.add, onDone: () => done = true);
      await Future<void>.delayed(Duration.zero);
      final captures = engine.captures, reads = engine.dialogReads;
      for (var i = 0; i < 5; i++) {
        clock = clock.add(const Duration(milliseconds: 500));
        await Future<void>.delayed(const Duration(milliseconds: 550));
      }
      expect(errors, isEmpty);
      expect(done, isTrue);
      expect(engine.captures, captures);
      expect(engine.dialogReads, reads);
      expect(service.liveStateFor(1), isNull);
      await subscription.cancel();
    });
  }

  test('transient preview errors remain visible and polling resumes', () async {
    await Future<void>.delayed(Duration.zero);
    clock = clock.add(const Duration(seconds: 1));
    engine.lostSession = 'browser_engine_unavailable';
    final errors = <Object>[];
    var done = false;
    final subscription = service
        .watchLive(sessionId)
        .listen((_) {}, onError: errors.add, onDone: () => done = true);
    await Future<void>.delayed(Duration.zero);
    expect(errors, hasLength(1));
    expect(done, isFalse);
    engine.lostSession = null;
    final before = engine.captures;
    clock = clock.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 550));
    expect(engine.captures, greaterThan(before));
    expect(service.liveStateFor(1), isNotNull);
    await subscription.cancel();
  });

  test(
    'facade tells WebView engines when human takeover starts and ends',
    () async {
      await service.requestTakeover(sessionId, 'user');
      await service.endTakeover(sessionId);
      expect(engine.takeoverChanges, [(sessionId, true), (sessionId, false)]);
    },
  );

  test(
    'tab switch preserves takeover and discards the previous live frame',
    () async {
      await service.requestTakeover(sessionId, 'user');
      await Future<void>.delayed(Duration.zero);
      clock = clock.add(const Duration(seconds: 1));
      engine.captureGate = Completer<Uint8List?>();
      engine.captureStarted = Completer<void>();
      final subscription = service.watchLive(sessionId).listen((_) {});
      await engine.captureStarted!.future;
      expect(engine.captures, greaterThan(0));
      await service.switchLiveTab(sessionId, 'child', userInitiated: true);
      expect(service.liveStateFor(1)?.url?.host, 'child.example');
      expect(service.liveStateFor(1)?.url?.query, isEmpty);
      expect(service.liveStateFor(1)?.inTakeover, isTrue);
      expect(service.liveStateFor(1)?.thumbnail, isNull);
      final oldCapture = engine.captureGate!;
      engine.captureGate = null;
      oldCapture.complete(Uint8List.fromList([1, 2, 3]));
      await Future<void>.delayed(Duration.zero);
      expect(service.liveStateFor(1)?.thumbnail, [255, 216, 255]);
      expect(engine.captures, greaterThan(1));
      await subscription.cancel();
      await service.endTakeover(sessionId);
      expect(service.liveStateFor(1)?.inTakeover, isFalse);
    },
  );

  test(
    'agent tab switch waits for takeover and requires a fresh observation',
    () async {
      await service.requestTakeover(sessionId, 'user');
      final previous = engine.tabIdentity;
      final waiting = service.switchLiveTab(sessionId, 'child');
      final refused = expectLater(
        waiting,
        throwsA(isA<BrowserTakeoverResumedException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(engine.tabIdentity, same(previous));
      await service.endTakeover(sessionId);
      await refused;
      expect(engine.tabIdentity, same(previous));
    },
  );

  test('human tab switch requires an active takeover', () async {
    await expectLater(
      service.switchLiveTab(sessionId, 'child', userInitiated: true),
      throwsA(isA<BrowserSessionException>()),
    );
  });

  test('SF7 switch queues a fresh frame without any live watcher', () async {
    await Future<void>.delayed(Duration.zero);
    engine.captureGate = Completer<Uint8List?>();
    engine.captureStarted = Completer<void>();
    await service.switchLiveTab(sessionId, 'first');
    await engine.captureStarted!.future;
    final old = engine.captureGate!;
    engine.captureGate = null;
    await service.switchLiveTab(sessionId, 'second');
    old.complete(Uint8List.fromList([1, 2, 3]));
    await Future<void>.delayed(Duration.zero);
    expect(service.liveStateFor(1)?.thumbnail, [255, 216, 255]);
  });

  test('SF7 selected loading state is kept', () async {
    await service.switchLiveTab(sessionId, 'child');
    expect(service.liveStateFor(1)?.loading, isTrue);
  });

  test('SF7 tab selection keeps title and loading', () async {
    await service.switchLiveTab(sessionId, 'child');
    expect(service.liveStateFor(1)?.title, 'Child title');
    expect(service.liveStateFor(1)?.loading, isTrue);
  });

  test('SF7 timed-out switch re-syncs the already selected tab', () async {
    engine.selectionGate = Completer<BrowserLiveTabSelection>();
    await expectLater(
      service.switchLiveTab(sessionId, 'child'),
      throwsA(isA<TimeoutException>()),
    );
    expect(service.liveStateFor(1)?.url?.host, 'child.example');
    expect(service.liveStateFor(1)?.inTakeover, isFalse);
    engine.selectionGate!.complete(engine.selection!);
  });

  test(
    'takeover holds an action and hand-back asks for a new snapshot',
    () async {
      await service.requestTakeover(sessionId, 'login');
      final action = service.act(
        runId: 1,
        sessionId: sessionId,
        request: const BrowserActionRequest(doc: 'a', action: 'click'),
      );
      final completed = expectLater(
        action,
        throwsA(isA<BrowserTakeoverResumedException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(engine.actions, 0);
      expect(service.liveStateFor(1)?.inTakeover, true);
      await service.endTakeover(sessionId);
      await completed;
      expect(
        (await service.snapshot(runId: 1, sessionId: sessionId)).title,
        'Fresh page',
      );
      expect(engine.actions, 0);
    },
  );

  test('cancellation stops an action held in takeover', () async {
    await service.requestTakeover(sessionId, 'captcha');
    var cancelled = false;
    final action = service.act(
      runId: 1,
      sessionId: sessionId,
      request: const BrowserActionRequest(doc: 'a', action: 'click'),
      isCancelled: () => cancelled,
    );
    cancelled = true;
    await expectLater(action, throwsA(isA<BrowserSessionException>()));
    expect(engine.actions, 0);
  });

  test('dialog inspection waits for hand-back too', () async {
    await service.requestTakeover(sessionId, 'dialog');
    final result = service.pendingDialog(runId: 1, sessionId: sessionId);
    final completed = expectLater(
      result,
      throwsA(isA<BrowserTakeoverResumedException>()),
    );
    var settled = false;
    unawaited(
      completed.then((_) {
        settled = true;
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(service.liveStateFor(1)?.inTakeover, true);
    expect(settled, isFalse);
    await service.endTakeover(sessionId);
    await completed;
  });

  test('live state emits a safe URL, takeover and thumbnail', () async {
    final states = <Object?>[];
    final subscription = service.watchRunLive(1).listen(states.add);
    await service.snapshot(runId: 1, sessionId: sessionId);
    await service.requestTakeover(sessionId, 'login');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(states, isNotEmpty);
    expect(service.liveStateFor(1)?.url?.query, isEmpty);
    expect(service.liveStateFor(1)?.title, 'Fresh page');
    expect(service.liveStateFor(1)?.thumbnail, [255, 216, 255]);
    expect(engine.captures, greaterThan(0));
    await subscription.cancel();
  });

  test('native navigation refreshes safe address during takeover', () async {
    final observed = <AgentBrowserLiveState>[];
    final subscription = service.watchLive(sessionId).listen(observed.add);
    await service.requestTakeover(sessionId, 'login');
    engine.navigationEvents.add(
      BrowserLiveNavigation(
        sessionId: sessionId,
        url: Uri.parse('https://example.org/next?secret=value#private'),
        title: 'Next page',
        canGoBack: true,
        canGoForward: false,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(service.liveStateFor(1)?.url.toString(), 'https://example.org/next');
    expect(service.liveStateFor(1)?.title, 'Next page');
    expect(service.liveStateFor(1)?.canGoBack, isTrue);
    expect(
      service.session(runId: 1, sessionId: sessionId)?.currentUrl?.query,
      'secret=value',
    );
    expect(observed.last.url?.host, 'example.org');

    engine.navigationEvents.add(
      BrowserLiveNavigation(
        sessionId: sessionId,
        url: Uri.parse('http://127.0.0.1/private'),
        title: 'Blocked',
        canGoBack: false,
        canGoForward: false,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(service.liveStateFor(1)?.url?.host, 'example.org');
    await subscription.cancel();
  });

  test('attached thumbnail capture is throttled', () async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final subscription = service.watchLive(sessionId).listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final before = engine.captures;
    expect(before, greaterThan(0));
    clock = clock.add(const Duration(milliseconds: 1500));
    await Future<void>.delayed(const Duration(milliseconds: 550));
    expect(engine.captures, before + 1);
    await subscription.cancel();
  });

  test('downloads enter workspace with a 50 MB cap', () async {
    engine.downloads.add(
      const BrowserDownloadCandidate(
        path: '/private/first',
        name: '../unsafe.txt',
        bytes: 18,
      ),
    );
    final saved = await service.collectDownloadedFiles(1);
    expect(saved.single.fileId, 7);
    expect(saved.single.name, 'unsafe.txt');
    expect(engine.acknowledged, ['/private/first']);
    engine.downloads.add(
      const BrowserDownloadCandidate(
        path: '/private/large',
        name: 'large.bin',
        bytes: 50 * 1024 * 1024 + 1,
      ),
    );
    await expectLater(
      service.collectDownloadedFiles(1),
      throwsA(isA<BrowserSessionException>()),
    );
    expect(engine.acknowledged, ['/private/first', '/private/large']);
  });

  test('user navigation is refused unless the user holds control', () async {
    await expectLater(
      service.userNavigate(sessionId, AgentBrowserUserNavigation.reload),
      throwsA(
        isA<BrowserSessionException>().having(
          (error) => error.errorType,
          'errorType',
          'browser_takeover_required',
        ),
      ),
    );
    expect(engine.navigations, ['open:example.com']);
  });

  test(
    'user navigation runs during takeover and updates the live address',
    () async {
      await service.requestTakeover(sessionId, 'user');
      final opened = await service.userNavigate(
        sessionId,
        AgentBrowserUserNavigation.open,
        url: 'https://example.org/help?token=secret',
      );
      expect(opened.isSuccess, isTrue);
      expect(service.liveStateFor(1)?.url?.host, 'example.org');
      expect(service.liveStateFor(1)?.url?.query, isEmpty);
      expect(service.liveStateFor(1)?.inTakeover, isTrue);

      final back = await service.userNavigate(
        sessionId,
        AgentBrowserUserNavigation.back,
      );
      expect(back.isSuccess, isTrue);
      expect(service.liveStateFor(1)?.url?.path, '/previous');
      expect(service.liveStateFor(1)?.canGoForward, isTrue);
      await service.userNavigate(sessionId, AgentBrowserUserNavigation.reload);
      expect(engine.navigations, [
        'open:example.com',
        'open:example.org',
        'back',
        'reload',
      ]);
      expect(service.liveStateFor(1)?.loading, isFalse);
    },
  );

  test('user navigation keeps the URL policy', () async {
    await service.requestTakeover(sessionId, 'user');
    final result = await service.userNavigate(
      sessionId,
      AgentBrowserUserNavigation.open,
      url: 'file:///etc/passwd',
    );
    expect(result.isSuccess, isFalse);
    expect(result.status, BrowserNavigationStatus.blocked);
    expect(engine.navigations, ['open:example.com']);
  });

  test('forget site and forget all erase cookie-backed listings', () async {
    expect(await service.listAgentBrowserSites(), ['example.com']);
    await service.forgetAgentBrowserSite('example.com');
    expect(engine.forgotten, ['example.com']);
    expect(await service.listAgentBrowserSites(), isEmpty);
    await service.forgetAgentBrowserData();
    expect(engine.wiped, 1);
    expect(sites.values, isEmpty);
  });
}
