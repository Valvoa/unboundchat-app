// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

/// Records shared-profile erasure and can hold it at the privacy boundary.
class RecordingBrowserProfileEngine extends Fake
    implements BrowserSessionEngine, BrowserProfileSessionEngine {
  final closedSessions = <String>[];
  final closeEntered = Completer<void>();
  Completer<void>? releaseClose;
  void Function(String)? observe;

  int opens = 0;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    opens++;
    return BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
        now: DateTime.utc(2026),
      ),
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closedSessions.add(sessionId);
    observe?.call('browser_close:entered');
    if (!closeEntered.isCompleted) closeEntered.complete();
    await releaseClose?.future;
    observe?.call('browser_close:done');
  }

  int erasures = 0;
  final domains = <String>{'signed-in.example'};
  final erasureEntered = Completer<void>();
  Completer<void>? releaseErasure;
  Object? erasureError;

  @override
  Future<void> forgetAllData() async {
    observe?.call('browser_erase:entered');
    erasures++;
    if (!erasureEntered.isCompleted) erasureEntered.complete();
    await releaseErasure?.future;
    if (erasureError case final error?) throw error;
    domains.clear();
    observe?.call('browser_erase:done');
  }

  int cookieReads = 0;
  int siteForgets = 0;

  @override
  Future<void> forgetSiteCookies(
    String domain,
    Iterable<String> visitedHosts,
  ) async {
    siteForgets++;
    domains.remove(domain);
  }

  @override
  Future<Set<String>> cookieDomains(Iterable<String> visitedHosts) async {
    cookieReads++;
    return Set.of(domains);
  }
}
