// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:image/image.dart' as img;
import 'package:unboundchat/features/agent/data/providers/agent_browser_controls_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_live_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';

/// A scriptable live browser for widget tests and goldens.
///
/// It records every control call and publishes live-state changes (for
/// example, entering takeover) the way the session service does.
class FakeAgentBrowserControls implements AgentBrowserControls {
  FakeAgentBrowserControls({
    AgentBrowserLiveState? initial,
    this.surface = AgentBrowserLiveSurface.nativeView,
    this.pageSize = const Size(1280, 900),
    this.sites = const [],
    this.view,
  }) : _current = initial;

  AgentBrowserLiveSurface surface;

  @override
  Size pageSize;

  /// Widget returned by [buildLiveView]; stands in for the platform view.
  Widget? view;

  List<String> sites;

  final calls = <String>[];
  final taps = <Offset>[];
  final scrolls = <Offset>[];
  final typed = <String>[];
  final keys = <String>[];
  final inputOrder = <String>[];
  final navigations = <(AgentBrowserUserNavigation, String?)>[];
  int buildLiveViewCount = 0;

  AgentBrowserLiveState? _current;
  final _changes = StreamController<AgentBrowserLiveState?>.broadcast();

  /// The latest published state.
  AgentBrowserLiveState? get current => _current;

  /// Publishes [state] to every watcher of the run.
  void publish(AgentBrowserLiveState? state) {
    _current = state;
    _changes.add(state);
  }

  /// Publishes a transient preview failure, as the session service does.
  void publishError(Object error) => _changes.addError(error);

  /// Provider overrides wiring this fake into the widget tree.
  List<Override> get overrides => [
    agentBrowserControlsProvider.overrideWithValue(this),
    agentBrowserLiveStateProvider.overrideWith(
      (ref, runId) => Stream.multi((sink) {
        sink.add(_current);
        final subscription = _changes.stream.listen(
          sink.add,
          onError: sink.addError,
        );
        sink.onCancel = subscription.cancel;
      }),
    ),
    agentBrowserSignedInSitesProvider.overrideWith(
      (ref) async => List.of(sites),
    ),
  ];

  /// Synchronous overrides for goldens, where tickers (and therefore
  /// Riverpod stream listeners) are paused.
  List<Override> staticOverrides(int runId) => [
    agentBrowserControlsProvider.overrideWithValue(this),
    agentBrowserLiveStateProvider(runId).overrideWithValue(AsyncData(_current)),
    agentBrowserSignedInSitesProvider.overrideWithValue(
      AsyncData(List.of(sites)),
    ),
  ];

  @override
  AgentBrowserLiveSurface surfaceFor(String sessionId) => surface;

  @override
  Widget? buildLiveView(String sessionId) {
    buildLiveViewCount++;
    final page = view;
    if (page == null) return null;
    // Like the engine's live widget: the page keeps its own viewport size
    // and is scaled to fit the panel.
    return FittedBox(
      fit: BoxFit.contain,
      child: SizedBox(
        width: pageSize.width,
        height: pageSize.height,
        child: page,
      ),
    );
  }

  @override
  Future<void> takeControl(String sessionId) async {
    calls.add('takeControl:$sessionId');
    final state = _current;
    if (state != null) publish(state.copyWith(inTakeover: true));
  }

  @override
  Future<void> giveBack(String sessionId) async {
    calls.add('giveBack:$sessionId');
    final state = _current;
    if (state != null) publish(state.copyWith(inTakeover: false));
  }

  @override
  Future<bool> navigate(
    String sessionId,
    AgentBrowserUserNavigation action, {
    String? url,
  }) async {
    navigations.add((action, url));
    return true;
  }

  final dialogAnswers = <(AgentBrowserDialog, bool, String?)>[];
  Future<bool> Function(AgentBrowserDialog, bool, String?)? onAnswerDialog;

  @override
  AgentBrowserDialog? pendingDialog(String sessionId) =>
      _current?.sessionId == sessionId ? _current?.pendingDialog : null;

  @override
  Future<bool> answerDialog(
    AgentBrowserDialog dialog, {
    required bool accept,
    String? text,
  }) async {
    dialogAnswers.add((dialog, accept, text));
    if (onAnswerDialog != null) return onAnswerDialog!(dialog, accept, text);
    return true;
  }

  @override
  Future<void> tap(String sessionId, Offset pagePoint) async {
    taps.add(pagePoint);
  }

  @override
  Future<void> scroll(String sessionId, Offset delta) async {
    scrolls.add(delta);
  }

  @override
  Future<void> typeText(String sessionId, String text) async {
    typed.add(text);
    inputOrder.add('text');
  }

  @override
  Future<void> pressKey(String sessionId, String key) async {
    keys.add(key);
    inputOrder.add('key:$key');
  }

  @override
  Future<List<String>> signedInSites() async => List.of(sites);

  @override
  Future<void> forgetSite(String domain) async {
    calls.add('forgetSite:$domain');
    sites = [
      for (final site in sites)
        if (site != domain) site,
    ];
  }

  @override
  Future<void> forgetAllSites() async {
    calls.add('forgetAll');
    sites = const [];
  }
}

/// A representative live state on a long, realistic page.
AgentBrowserLiveState sampleLiveState({
  bool inTakeover = false,
  bool loading = false,
  Uint8List? thumbnail,
  String url = 'https://www.northwind-outfitters.com/account/orders',
  String? title = 'Your orders — Northwind Outfitters',
}) {
  return AgentBrowserLiveState(
    sessionId: 'browser-session-1',
    runId: 41,
    url: Uri.parse(url),
    title: title,
    loading: loading,
    canGoBack: true,
    inTakeover: inTakeover,
    thumbnail: thumbnail,
  );
}

/// A synthetic, representative page screenshot (PNG) for thumbnails.
Uint8List samplePageThumbnail({int width = 480, int height = 338}) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(250, 250, 248));
  // Top navigation bar.
  img.fillRect(
    image,
    x1: 0,
    y1: 0,
    x2: width,
    y2: 34,
    color: img.ColorRgb8(24, 39, 58),
  );
  img.fillRect(
    image,
    x1: 16,
    y1: 11,
    x2: 96,
    y2: 23,
    color: img.ColorRgb8(236, 240, 245),
  );
  for (var i = 0; i < 3; i++) {
    img.fillRect(
      image,
      x1: width - 170 + i * 52,
      y1: 14,
      x2: width - 130 + i * 52,
      y2: 20,
      color: img.ColorRgb8(150, 165, 185),
    );
  }
  // Heading and order cards.
  img.fillRect(
    image,
    x1: 24,
    y1: 54,
    x2: 210,
    y2: 70,
    color: img.ColorRgb8(40, 44, 52),
  );
  for (var row = 0; row < 3; row++) {
    final top = 90 + row * 78;
    img.fillRect(
      image,
      x1: 24,
      y1: top,
      x2: width - 24,
      y2: top + 64,
      color: img.ColorRgb8(255, 255, 255),
    );
    img.drawRect(
      image,
      x1: 24,
      y1: top,
      x2: width - 24,
      y2: top + 64,
      color: img.ColorRgb8(223, 226, 232),
    );
    img.fillRect(
      image,
      x1: 36,
      y1: top + 12,
      x2: 76,
      y2: top + 52,
      color: img.ColorRgb8(214, 222, 233),
    );
    img.fillRect(
      image,
      x1: 90,
      y1: top + 16,
      x2: 250,
      y2: top + 26,
      color: img.ColorRgb8(60, 66, 78),
    );
    img.fillRect(
      image,
      x1: 90,
      y1: top + 36,
      x2: 200,
      y2: top + 44,
      color: img.ColorRgb8(160, 166, 178),
    );
    img.fillRect(
      image,
      x1: width - 128,
      y1: top + 20,
      x2: width - 40,
      y2: top + 44,
      color: img.ColorRgb8(37, 99, 235),
    );
  }
  return Uint8List.fromList(img.encodePng(image));
}

/// A Flutter-drawn stand-in for the platform WebView in widget tests and
/// goldens. Counts taps so tests can prove whether input reached the page.
class FakeLivePage extends StatelessWidget {
  const FakeLivePage({super.key, this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF28303C);
    const muted = Color(0xFFA0A6B2);
    const line = Color(0xFFDFE2E8);
    return GestureDetector(
      key: const ValueKey('fake-live-page'),
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: ColoredBox(
        color: const Color(0xFFFAFAF8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 44,
              color: const Color(0xFF18273A),
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  Container(
                    width: 96,
                    height: 12,
                    color: const Color(0xFFECF0F5),
                  ),
                  const Spacer(),
                  for (var i = 0; i < 3; i++)
                    Container(
                      width: 44,
                      height: 7,
                      margin: const EdgeInsets.only(left: 14),
                      color: const Color(0xFF96A5B9),
                    ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 24, 28, 0),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final rows = ((constraints.maxHeight - 40) / 86)
                        .floor()
                        .clamp(1, 6);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(width: 220, height: 16, color: ink),
                        const SizedBox(height: 22),
                        for (var i = 0; i < rows; i++)
                          Container(
                            height: 70,
                            margin: const EdgeInsets.only(bottom: 16),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              border: Border.all(color: line),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            padding: const EdgeInsets.all(12),
                            child: Row(
                              children: [
                                Container(
                                  width: 46,
                                  height: 46,
                                  color: const Color(0xFFD6DEE9),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      FractionallySizedBox(
                                        widthFactor: 0.55,
                                        child: Container(
                                          height: 10,
                                          color: ink,
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      FractionallySizedBox(
                                        widthFactor: 0.35,
                                        child: Container(
                                          height: 8,
                                          color: muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Container(
                                  width: 88,
                                  height: 28,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF2563EB),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
