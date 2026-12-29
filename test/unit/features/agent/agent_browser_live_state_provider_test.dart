// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_live_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

/// Counts the preview captures the live view asks the engine for.
class _Engine extends Fake
    implements BrowserSessionEngine, BrowserLiveSessionEngine {
  int captures = 0;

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
  Future<Uint8List?> captureLiveThumbnail(
    String sessionId, {
    bool force = false,
  }) async {
    captures++;
    return Uint8List.fromList([255, 216, 255]);
  }

  @override
  Widget? buildLiveView(String sessionId) => null;

  @override
  Future<void> closeSession(String sessionId) async {}
}

void main() {
  // After one agent turn opened a browser the whole app once lagged until
  // restart. The run card's live tile had watched the run once, and the
  // provider outlived the tile, so the 500 ms preview capture never stopped.
  // Opening and leaving that chat must not leave any capture behind.
  // Real time on purpose: stream cancellation completes through root-zone
  // futures that a fake-async test clock never flushes.
  test('leaving the browser tile stops its preview capture', () async {
    final engine = _Engine();
    final service = AgentBrowserSessionService(engine: engine);
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(service.dispose);
    addTearDown(container.dispose);
    await service.openUrl(runId: 1, url: 'https://example.com/');

    for (var visit = 0; visit < 3; visit++) {
      final tile = container.listen(
        agentBrowserLiveStateProvider(1),
        (_, _) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(tile.read().asData?.value?.runId, 1);
      tile.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final afterLastVisit = engine.captures;
    expect(afterLastVisit, greaterThan(0));

    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(
      engine.captures,
      afterLastVisit,
      reason: 'no tile is mounted, so nothing may capture previews',
    );
  });
}
