import 'dart:async';

import '../../../core/async/bounded.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../logging/log_events.dart';
import 'agent_browser_session_service.dart';
import 'browser_page_agent_script.dart';

/// Raw dispatch that retains its native owner until the actual CDP reply.
/// [WebView2PageAgent.send] supplies the shared request deadline.
typedef WebView2CdpSender =
    Future<Object?> Function(String method, Map<String, Object?> arguments);

/// Page-agent replies from the owning WebView2 isolated world.
///
/// Create one owner per action/read. Setup, input and Promise settlement share
/// Android's 25-second budget. The transport retains any unsettled native call;
/// a timed-out owner must never permit another action to borrow that call.
class WebView2PageAgent {
  WebView2PageAgent({
    required this.transport,
    required this.agent,
    required this.isCurrent,
    this.deadline = requestDeadline,
  });

  /// Matches AndroidBrowserActionChannel's overall request deadline.
  static const requestDeadline = Duration(seconds: 25);

  final WebView2CdpSender transport;
  final BrowserPageAgentScript agent;
  final bool Function() isCurrent;
  final Duration deadline;
  final _clock = Stopwatch()..start();
  int? _context;

  void _requireCurrent() {
    if (!isCurrent()) throw const BrowserSessionException.cancelled();
  }

  /// Uses the remaining owner budget, including native input commands.
  Future<Object?> send(String method, Map<String, Object?> args) async {
    _requireCurrent();
    final remaining = deadline - _clock.elapsed;
    if (remaining <= Duration.zero) {
      throw TimeoutException('browser_native_action_timeout');
    }
    final result = await bounded<Object?>(
      Future<Object?>.sync(() => transport(method, args)),
      within: remaining,
      onTimeout: LogEvents.performanceBoundedOperationFailed,
    );
    _requireCurrent();
    return result;
  }

  /// Requires the structured result used by Windows input actions.
  Future<Map<String, Object?>> callMap(
    String method,
    Map<String, Object?> args,
  ) async {
    final value = await call(method, args);
    if (value is! Map) throw _invalidReply;
    return Map<String, Object?>.from(value);
  }

  /// Reads resolved values, including boolean waitStable replies.
  Future<Object?> call(String method, Map<String, Object?> args) async {
    final result = await _evaluate(method, args, returnByValue: true);
    if (!result.containsKey('value')) throw _invalidReply;
    return result['value'];
  }

  /// Keeps native input pinned to a node in the same isolated world.
  Future<String?> targetObject(Map<String, Object?> owner) async {
    final result = await _evaluate('inputTarget', owner, returnByValue: false);
    return result['objectId'] as String?;
  }

  Future<int> _createWorld() async {
    final tree = await send('Page.getFrameTree', {});
    final frameTree = tree is Map ? tree['frameTree'] : null;
    final frame = frameTree is Map ? frameTree['frame'] : null;
    if (frame is! Map || frame['id'] is! String) throw _invalidReply;
    final world = await send('Page.createIsolatedWorld', {
      'frameId': frame['id'],
      'worldName': agent.contentWorld.name,
    });
    final context = world is Map ? world['executionContextId'] : null;
    if (context is! int) throw _invalidReply;
    return context;
  }

  Future<Map> _evaluate(
    String method,
    Map<String, Object?> args, {
    required bool returnByValue,
  }) async {
    final context = _context ??= await _createWorld();
    final evaluated = await send('Runtime.evaluate', {
      'expression': agent.call(method, args),
      'contextId': context,
      'returnByValue': returnByValue,
      'awaitPromise': true,
    });
    if (evaluated is! Map) throw _invalidReply;
    if (evaluated.containsKey('exceptionDetails')) {
      // Exception text can contain page content. Expose only a fixed type.
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_native_action_unknown',
      );
    }
    final result = evaluated['result'];
    if (result is! Map) throw _invalidReply;
    return result;
  }

  static const _invalidReply = BrowserSessionException(
    status: BrowserNavigationStatus.failed,
    errorType: 'browser_native_reply_invalid',
  );
}
