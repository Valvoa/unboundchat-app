import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/storage/owned_file_lock.dart';

import '../../../features/agent/domain/agent_browser_session.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_browser_session_service.dart';

part 'playwright_browser_process_owner.dart';
part 'playwright_browser_process_records.dart';
part 'playwright_browser_process_record_codec.dart';
part 'playwright_browser_process_record_io.dart';
part 'playwright_browser_process_native.dart';
part 'playwright_browser_process_pidfd.dart';

/// Network decisions travel only over the child process's private stdin/stdout.
typedef BrowserRequestAuthorization =
    Future<String?> Function(String url, {required bool navigation});

/// Small injectable boundary between the browser engine and its owned process.
abstract interface class PlaywrightBrowserChannel {
  Future<Object?> request(
    String method, [
    Map<String, Object?> params = const {},
  ]);
  Future<void> close();
}

/// Setup admission that can be established before any profile deletion.
abstract interface class PlaywrightPreparedChannel {
  Future<void> prepare();
}

/// Navigation notices from the helper, separate from command replies.
abstract interface class PlaywrightBrowserEventChannel {
  Stream<PlaywrightLiveNavigation> get liveNavigations;
}

/// One bounded main-frame navigation sent by the Linux browser helper.
class PlaywrightLiveNavigation {
  const PlaywrightLiveNavigation({
    required this.url,
    required this.title,
    required this.canGoBack,
    required this.canGoForward,
  });

  final String url;
  final String title;
  final bool canGoBack;
  final bool canGoForward;
}

/// Fixed install paths; release builds never discover executables through PATH.
class PlaywrightBrowserPaths {
  const PlaywrightBrowserPaths({
    required this.node,
    required this.driver,
    required this.chromium,
    this.namespaceLauncher,
  });

  factory PlaywrightBrowserPaths.bundled() {
    final root = File(Platform.resolvedExecutable).parent.path;
    return PlaywrightBrowserPaths(
      node: '$root/data/browser/runtime/bin/node',
      driver: '$root/data/browser/driver.mjs',
      namespaceLauncher: '$root/data/browser/launch.sh',
      chromium:
          '$root/data/browser/chromium/chrome-headless-shell-linux64/chrome-headless-shell',
    );
  }

  final String node;
  final String driver;
  final String chromium;
  final String? namespaceLauncher;
}

/// Bounded JSON-line transport. Child diagnostics are drained, never logged:
/// Chromium errors may contain URLs, page text, or user profile paths.
class PlaywrightBrowserProcess
    implements
        PlaywrightBrowserChannel,
        PlaywrightBrowserEventChannel,
        PlaywrightPreparedChannel {
  PlaywrightBrowserProcess({
    required this.paths,
    required this.authorize,
    Future<Directory> Function()? ownerDirectory,
  }) : _owner = _LinuxProcessOwner(ownerDirectory ?? _defaultOwnerDirectory);

  static Future<Directory> _defaultOwnerDirectory() async => Directory(
    '${(await getApplicationSupportDirectory()).path}/agent-browser-native-owners',
  );

  /// Joins durable owners only after their original app process has ended.
  ///
  /// Live or uncertain foreign owners refuse recovery. Exact kernel and
  /// descriptor settlement must precede any owned staging cleanup.
  static Future<void> recoverRetiredOwners(Directory directory) =>
      _recoverRetiredBrowserOwners(directory);

  final PlaywrightBrowserPaths paths;
  final BrowserRequestAuthorization authorize;
  static const _maxResponse = 12 * 1024 * 1024;
  static const _maxCommand = 256 * 1024;
  final _pending = <int, Completer<Object?>>{};
  final _retiredRequests = <int>{};
  final _input = BytesBuilder(copy: false);
  final _authorizations = <String>{};
  final _liveNavigations =
      StreamController<PlaywrightLiveNavigation>.broadcast();
  @override
  Stream<PlaywrightLiveNavigation> get liveNavigations =>
      _liveNavigations.stream;
  Process? _process;
  Future<void>? _starting;
  Future<void>? _closing;
  StreamSubscription<List<int>>? _stdout;
  StreamSubscription<List<int>>? _stderr;
  var _nextId = 0;
  var _closed = false;
  final _LinuxProcessOwner _owner;
  final _ownerReady = Completer<Map<String, dynamic>>();
  final _stageReady = Completer<Map<String, dynamic>>();
  var _ownerAdmitted = false;
  Completer<Object?>? _closeReceipt;
  int? _closeCommandId;

  @override
  Future<void> prepare() async {
    if (_closed) throw const BrowserSessionException.cancelled();
    await (_starting ??= _start());
    if (_closed) throw const BrowserSessionException.cancelled();
  }

  Future<void> _start() async {
    if (_closed) throw const BrowserSessionException.cancelled();
    try {
      await _owner.create();
      if (_closed) throw const BrowserSessionException.cancelled();
      final process = await Process.start(
        paths.namespaceLauncher ?? '/usr/bin/unshare',
        [
          if (paths.namespaceLauncher == null) ...[
            '--user',
            '--map-current-user',
            '--keep-caps',
            '--mount',
            '--propagation',
            'private',
            '--',
          ],
          paths.node,
          paths.driver,
        ],
        includeParentEnvironment: false,
        environment: {
          for (final key in const [
            'HOME',
            'PATH',
            'LANG',
            'LC_ALL',
            'TMPDIR',
            'XDG_RUNTIME_DIR',
          ])
            if (Platform.environment[key] case final String value) key: value,
          ..._owner.environment,
          'UNBOUND_BROWSER_PARENT_MNT': await Link(
            '/proc/self/ns/mnt',
          ).target(),
        },
      );
      _process = process;
      // Pin the actual Process.start child before accepting its private receipt.
      await _owner.captureChild(process.pid);
      _stdout = process.stdout.listen(
        _receive,
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserObservationTimedOut
                : LogEvents.agentBrowserObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'playwright_browser_process',
              operation: 'start',
              category: 'agent',
            ),
          );
          return _fail();
        },
        onDone: _fail,
      );
      _stderr = process.stderr.listen(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserObservationTimedOut
                : LogEvents.agentBrowserObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'playwright_browser_process',
              operation: 'start',
              category: 'agent',
            ),
          );
          return _fail();
        },
      );
      unawaited(
        process.stdin.done.then<void>(
          (_) {},
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentBrowserObservationTimedOut
                  : LogEvents.agentBrowserObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'playwright_browser_process',
                operation: 'start',
                category: 'agent',
              ),
            );
            return _fail();
          },
        ),
      );
      final receipt = await _ownerReady.future.timeout(
        const Duration(seconds: 5),
      );
      await _owner.validateChild(receipt, process.pid);
      if (_closed) throw const BrowserSessionException.cancelled();
      process.stdin.add(
        utf8.encode('${jsonEncode(_owner.stageAcknowledgment)}\n'),
      );
      final stageReceipt = await _stageReady.future.timeout(
        const Duration(seconds: 5),
      );
      await _owner.validateStage(stageReceipt, process.pid);
      if (_closed) throw const BrowserSessionException.cancelled();
      _ownerAdmitted = true;
    } on BrowserSessionException {
      rethrow;
    } catch (error) {
      // The engine retains this exact channel's close debt; setup never grants
      // profile access when native ownership could not be established.
      AppLogger.instance.event(
        LogEvents.agentBrowserSessionCleanupDegraded,
        fields: {
          'operation': LogValue.token('linux_helper_admission'),
          'failureType': LogValue.errorType(error),
        },
      );
      throw _unavailable;
    }
  }

  @override
  Future<Object?> request(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    if (_closed) throw const BrowserSessionException.cancelled();
    await (_starting ??= _start());
    if (_closed) throw const BrowserSessionException.cancelled();
    final id = ++_nextId;
    final bytes = utf8.encode(
      '${jsonEncode({'id': id, 'method': method, 'params': params})}\n',
    );
    if (bytes.length > _maxCommand) throw _invalid;
    final pending = Completer<Object?>();
    _pending[id] = pending;
    _process!.stdin.add(bytes);
    try {
      return await pending.future.timeout(const Duration(seconds: 25));
    } on TimeoutException {
      // A slow page action has an unknown outcome. Keep the browser alive so
      // the next snapshot can recover once the queued command settles.
      _retiredRequests.add(id);
      throw const BrowserSessionException.timedOut();
    } finally {
      _pending.remove(id);
    }
  }

  void _receive(List<int> bytes) {
    if (_closed && _closeReceipt == null) return;
    var offset = 0;
    while (offset < bytes.length) {
      final newline = bytes.indexOf(10, offset);
      final end = newline < 0 ? bytes.length : newline;
      if (_input.length + end - offset > _maxResponse) {
        _fail();
        return;
      }
      _input.add(bytes.sublist(offset, end));
      if (newline < 0) return;
      try {
        final message = jsonDecode(utf8.decode(_input.takeBytes()));
        if (message is! Map<String, dynamic>) throw const FormatException();
        _message(message);
        // log-hygiene: ignore _fail completes every pending caller with a typed engine failure.
      } on FormatException {
        _fail();
        return;
      }
      if (_closed && _closeReceipt == null) return;
      offset = end + 1;
    }
  }

  void _message(Map<String, dynamic> message) {
    if (_closed) {
      final receipt = _closeReceipt;
      if (receipt != null &&
          !receipt.isCompleted &&
          message['id'] == _closeCommandId) {
        final result = message['result'];
        if (result is Map && result.length == 1 && result['closed'] == true) {
          receipt.complete(result);
        } else {
          receipt.completeError(_unavailable);
        }
      }
      return;
    }
    if (message['event'] == 'owner_ready') {
      if (_ownerReady.isCompleted || _ownerAdmitted) {
        _fail();
      } else {
        _ownerReady.complete(message);
      }
      return;
    }
    if (message['event'] == 'owner_stage_ready') {
      if (!_ownerReady.isCompleted ||
          _stageReady.isCompleted ||
          _ownerAdmitted) {
        _fail();
      } else {
        _stageReady.complete(message);
      }
      return;
    }
    if (!_ownerAdmitted) {
      _fail();
      return;
    }
    if (message['event'] == 'authorize') {
      final requestId = message['requestId'];
      final url = message['url'];
      final navigation = message['navigation'];
      if (requestId is! String ||
          requestId.length > 200 ||
          url is! String ||
          url.length > 2048 ||
          navigation is! bool) {
        _fail();
        return;
      }
      if (_authorizations.length >= 256 || !_authorizations.add(requestId)) {
        _fail();
        return;
      }
      // Authorization must not block delivery of other responses or close.
      unawaited(_authorize(requestId, url, navigation));
      return;
    }
    if (message['event'] == 'navigationBlocked') return;
    if (message['event'] == 'live_navigated') {
      final url = message['url'];
      final title = message['title'];
      if (url is! String ||
          url.length > 2048 ||
          title is! String ||
          title.length > 300 ||
          message['hasBack'] is! bool ||
          message['hasForward'] is! bool) {
        _fail();
        return;
      }
      _liveNavigations.add(
        PlaywrightLiveNavigation(
          url: url,
          title: title,
          canGoBack: message['hasBack'] as bool,
          canGoForward: message['hasForward'] as bool,
        ),
      );
      return;
    }
    final id = message['id'];
    final pending = id is int ? _pending.remove(id) : null;
    if (pending == null) {
      if (id is int && _retiredRequests.remove(id)) return;
      _fail();
      return;
    }
    final error = message['error'];
    if (error is Map<String, dynamic>) {
      pending.completeError(_remoteError(error));
    } else if (message.containsKey('result')) {
      pending.complete(message['result']);
    } else {
      pending.completeError(_unavailable);
      _fail();
    }
  }

  Future<void> _authorize(String id, String url, bool navigation) async {
    String? reason;
    try {
      reason = await authorize(
        url,
        navigation: navigation,
      ).timeout(const Duration(seconds: 4));
      // log-hygiene: ignore The denied authorization is returned to the helper and navigation caller.
    } on Object {
      reason = 'blocked_url_host';
    }
    _authorizations.remove(id);
    if (_closed) return;
    try {
      _process!.stdin.add(
        utf8.encode(
          '${jsonEncode({'authorization': id, 'allow': reason == null, 'reason': ?reason})}\n',
        ),
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentBrowserSessionCleanupDegraded,
        fields: {
          'operation': LogValue.token('linux_authorization_reply'),
          'failureType': LogValue.errorType(error),
        },
      );
      _fail();
    }
  }

  void _fail() {
    _closed = true;
    unawaited(_liveNavigations.close());
    _input.clear();
    _authorizations.clear();
    _retiredRequests.clear();
    for (final pending in _pending.values) {
      pending.completeError(_unavailable);
    }
    _pending.clear();
    final receipt = _closeReceipt;
    if (receipt != null && !receipt.isCompleted) {
      receipt.completeError(_unavailable);
    }
    if (!_ownerReady.isCompleted) {
      _ownerReady.complete({'event': 'owner_failed'});
    }
    if (!_stageReady.isCompleted) {
      _stageReady.complete({'event': 'owner_failed'});
    }
  }

  @override
  Future<void> close() =>
      _closing ??= _close().whenComplete(() => _closing = null);

  Future<void> _close() async {
    _fail();
    final starting = _starting;
    if (starting != null) {
      try {
        await starting;
        // log-hygiene: ignore The original request caller receives the same startup failure.
      } on BrowserSessionException {
        // Setup may already own a helper or native descriptors. Its typed
        // failure is delivered to the opener; cleanup still joins that owner.
      }
    }
    final process = _process;
    if (process != null && _ownerAdmitted) {
      // Let Chromium flush its persistent profile through its normal close.
      // This ACK is useful but never proves all descendants or writers gone.
      final receipt = Completer<Object?>();
      _closeReceipt = receipt;
      _closeCommandId = ++_nextId;
      try {
        process.stdin.add(
          utf8.encode(
            '${jsonEncode({'id': _closeCommandId, 'method': 'close', 'params': <String, Object?>{}})}\n',
          ),
        );
        await receipt.future.timeout(const Duration(seconds: 4));
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.agentBrowserSessionCleanupDegraded,
          fields: {
            'operation': LogValue.token('linux_helper_graceful_close'),
            'failureType': LogValue.errorType(error),
          },
        );
      } finally {
        _closeReceipt = null;
      }
    }
    // Neither a pipe close nor helper exit proves Chromium/profile writers
    // are gone. Only the exact kernel subtree's populated=0 grants cleanup.
    await _owner.killAndJoin(process);
    await _stdout?.cancel();
    await _stderr?.cancel();
    await _owner.release();
  }

  static BrowserSessionException _remoteError(Map<String, dynamic> error) {
    if (const {
      'tab_stale_dialog',
      'tab_unknown',
      'tab_retired',
    }.contains(error['code'])) {
      return const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_dialog_changed',
      );
    }
    if (error['code'] == 'dialog_pending') {
      return const BrowserSessionException.dialogPending();
    }
    if (error['code'] == 'browser_navigation_blocked') {
      const reasons = {
        'blocked_url_host',
        'cross_domain_requires_confirmation',
        'blocked_url_scheme',
        'invalid_url',
        'blocked_url_credentials',
      };
      final reason = error['reason'];
      return BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: reasons.contains(reason)
            ? reason as String
            : 'blocked_url_host',
      );
    }
    if (error['reason'] == 'timeout') {
      return const BrowserSessionException.timedOut();
    }
    const codes = {
      'browser_engine_unavailable',
      'browser_navigation_failed',
      'browser_page_bridge_unavailable',
      'browser_invalid_request',
      'browser_submit_target_changed',
      'browser_submit_payload_changed',
      'browser_submit_payload_unverifiable',
    };
    return BrowserSessionException(
      status: (error['code'] as String?)?.startsWith('browser_submit_') == true
          ? BrowserNavigationStatus.blocked
          : BrowserNavigationStatus.failed,
      errorType: codes.contains(error['code'])
          ? error['code'] as String
          : 'browser_engine_unavailable',
    );
  }

  static const _unavailable = BrowserSessionException(
    status: BrowserNavigationStatus.failed,
    errorType: 'browser_engine_unavailable',
  );
  static const _invalid = BrowserSessionException(
    status: BrowserNavigationStatus.failed,
    errorType: 'browser_invalid_request',
  );
}
