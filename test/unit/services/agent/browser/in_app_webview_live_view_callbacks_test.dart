// SPDX-License-Identifier: MIT
// Models flutter_inappwebview_android 1.1.3 callback ownership for a retained
// session WebView shown in the live view (phone check 1.5.157, N18).
//
// Native callbacks for a WebView go to the Dart handler of the channel
// `com.pichillilorenzo/flutter_inappwebview_<id>`. The headless controller
// registers it; mounting the live view registers the live widget's controller
// under the same id. Unmounting a keep-alive widget disposes that controller
// but leaves its handler registered, and a disposed handler answers null. So
// after the user closed the live view, load-stop never reached the session:
// the agent's next navigation timed out after 20 s, the session was closed,
// and the open panel said "This browser session has ended" mid-run.
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

const _viewId = 'session-view';

/// The Dart handler registered for each WebView channel id.
class _Channels {
  final owners = <String, _Owner>{};
  final events = <String>[];

  /// What native does with a load-stop: hand it to the current handler.
  void loadStop(String id, Uri url) {
    final owner = owners[id];
    if (owner == null || owner.disposed) {
      events.add('load_stop_dropped');
      return;
    }
    owner.params?.onLoadStop?.call(
      InAppWebViewController.fromPlatform(platform: owner.controller),
      WebUri.uri(url),
    );
  }
}

class _Owner {
  _Owner(this.label, this.params, this.controller);
  final String label;
  final PlatformWebViewCreationParams? params;
  final PlatformInAppWebViewController controller;
  bool disposed = false;
}

class _Controller extends PlatformInAppWebViewController {
  _Controller(this.channels, super.params, {this.label = 'session'})
    : super.implementation() {
    final id = params.id;
    if (id is String) {
      channels.owners[id] = _Owner(label, params.webviewParams, this);
      channels.events.add('${label}_handler');
    }
  }

  final _Channels channels;
  final String label;

  @override
  Future<void> disposeKeepAlive(InAppWebViewKeepAlive keepAlive) async {
    channels.events.add('keep_alive_disposed');
  }

  @override
  void dispose({bool isKeepAlive = false}) {
    final id = params.id;
    final owner = id is String ? channels.owners[id] : null;
    if (owner == null || owner.controller != this) return;
    if (isKeepAlive) {
      // The plugin keeps the handler for a keep-alive view, but it is dead.
      owner.disposed = true;
    } else {
      channels.owners.remove(id);
    }
    channels.events.add('${label}_disposed');
  }
}

class _Headless extends PlatformHeadlessInAppWebView {
  _Headless(super.params) : super.implementation();
  @override
  String get id => _viewId;
  @override
  PlatformInAppWebViewController? get webViewController => null;
  @override
  Future<void> run() async {}
  @override
  Future<void> dispose() async {}
}

/// The live widget registers its own controller under the same id, as
/// AndroidInAppWebViewWidget._onPlatformViewCreated does.
class _LiveWidget extends PlatformInAppWebViewWidget {
  _LiveWidget(this.channels, super.params) : super.implementation();
  final _Channels channels;
  _Controller? _controller;

  @override
  Widget build(BuildContext context) {
    final controller = _controller ??= _Controller(
      channels,
      PlatformInAppWebViewControllerCreationParams(
        id: _viewId,
        webviewParams: params,
      ),
      label: 'live',
    );
    params.onWebViewCreated?.call(
      InAppWebViewController.fromPlatform(platform: controller),
    );
    return const SizedBox(width: 10, height: 10);
  }

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      InAppWebViewController.fromPlatform(platform: controller) as T;

  @override
  void dispose() => _controller?.dispose(isKeepAlive: params.keepAlive != null);
}

class _Platform extends InAppWebViewPlatform {
  final channels = _Channels();

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) => _Headless(params);

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _LiveWidget(channels, params);

  @override
  PlatformInAppWebViewController createPlatformInAppWebViewController(
    PlatformInAppWebViewControllerCreationParams params,
  ) => _Controller(channels, params);

  @override
  PlatformInAppWebViewController createPlatformInAppWebViewControllerStatic() =>
      _Controller(
        channels,
        const PlatformInAppWebViewControllerCreationParams(id: null),
        label: 'static',
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Platform platform;
  late InAppWebViewBrowserSessionEngine engine;
  late BrowserSession session;
  late List<Uri> stops;

  setUp(() {
    platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    stops = [];
    engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    final headless = HeadlessInAppWebView(
      onLoadStop: (_, url) => stops.add(url!.uriValue),
    );
    // The headless view's own controller owns the channel first.
    platform.createPlatformInAppWebViewController(
      PlatformInAppWebViewControllerCreationParams(
        id: _viewId,
        webviewParams: headless.platform.params,
      ),
    );
    session = BrowserSession.create(
      id: 'live',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(
      session,
      InAppWebViewController.fromPlatform(
        platform: platform.channels.owners[_viewId]!.controller,
      ),
      ownedView: headless,
    );
  });

  tearDown(() => engine.dispose());

  testWidgets('closing the live view returns callbacks to the session', (
    tester,
  ) async {
    await tester.pumpWidget(engine.buildLiveView(session.id)!);
    expect(platform.channels.owners[_viewId]!.label, 'live');
    platform.channels.loadStop(_viewId, Uri.parse('https://example.com/a'));
    expect(stops, [Uri.parse('https://example.com/a')]);

    await tester.pumpWidget(const SizedBox.shrink());
    platform.channels.loadStop(_viewId, Uri.parse('https://example.com/b'));

    expect(
      platform.channels.events,
      isNot(contains('load_stop_dropped')),
      reason: 'the next navigation would time out and close the session',
    );
    expect(stops.last, Uri.parse('https://example.com/b'));
    // The live widget let go first; only then did the session take over.
    expect(
      platform.channels.events.indexOf('live_disposed'),
      lessThan(platform.channels.events.lastIndexOf('session_handler')),
    );
  });

  testWidgets('reopening the live view hands the callbacks over again', (
    tester,
  ) async {
    await tester.pumpWidget(engine.buildLiveView(session.id)!);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(engine.buildLiveView(session.id)!);
    expect(platform.channels.owners[_viewId]!.label, 'live');
    await tester.pumpWidget(const SizedBox.shrink());
    platform.channels.loadStop(_viewId, Uri.parse('https://example.com/c'));
    expect(stops, [Uri.parse('https://example.com/c')]);
  });

  testWidgets('a closed session takes no callbacks back', (tester) async {
    await tester.pumpWidget(engine.buildLiveView(session.id)!);
    await engine.closeSession(session.id);
    final before = platform.channels.events.length;
    await tester.pumpWidget(const SizedBox.shrink());
    expect(
      platform.channels.events.skip(before),
      isNot(contains('session_handler')),
    );
  });
}
