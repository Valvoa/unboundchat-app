// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../core/errors/exceptions.dart';
import '../../../features/chat/domain/hermes_notification_preview.dart';
import '../../../features/hermes/hermes_messenger.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../notifications/notification_content_settings.dart';
import 'hermes_desktop_reply_source.dart';
import 'hermes_desktop_text.dart';

typedef HermesDesktopAlert = ({
  int id,
  String title,
  String body,
  String payload,
});

/// Serializes desktop alerts without owning the shared plugin's tap callback.
final class HermesDesktopNotifications with WidgetsBindingObserver {
  HermesDesktopNotifications({
    required this.replies,
    required this.readReply,
    required this.show,
    required this.cancel,
    required this.visibility,
    required this.strings,
    required this.isFocused,
    required this.openChat,
    required this.isCurrent,
    required this.restoreWindow,
    required this.tapPayloads,
    required this.routeTap,
    required this.readJournal,
    required this.writeJournal,
    AppLogger? logger,
  }) : _logger = logger ?? AppLogger.instance;

  final Stream<HermesDesktopReplyBatch> replies;
  final Future<HermesNotificationMessage?> Function(HermesDesktopReply)
  readReply;
  final Future<void> Function(HermesDesktopAlert) show;
  final Future<void> Function(int) cancel;
  final Future<NotificationContentVisibility> Function() visibility;
  final Map<String, String> Function() strings;
  final bool Function() isFocused;
  final int? Function() openChat;
  final bool Function() isCurrent;
  final Future<void> Function() restoreWindow;
  final Stream<String?> tapPayloads;
  final FutureOr<void> Function(String) routeTap;
  final Future<Set<int>> Function() readJournal;
  final Future<void> Function(Set<int>) writeJournal;
  final Set<int> _journal = {};
  final AppLogger _logger;
  final Set<int> _knownChats = {};
  final Map<int, String> _posted = {};
  // Focus/route events may clear the native slot before its tap arrives.
  final Map<int, String> _latest = {};
  final Map<int, String> _routed = {};
  // Per chat, the largest binding ID that had its one alert. Binding IDs
  // autoincrement, so a later message always has a larger ID.
  final Map<int, int> _announced = {};
  StreamSubscription<HermesDesktopReplyBatch>? _subscription;
  StreamSubscription<String?>? _taps;
  Future<void> _work = Future.value();
  bool _started = false;
  bool _disposed = false;
  bool _unavailable = false;
  int _privacyRevision = 0;

  /// Agent-run initialization owns the shared plugin and its action callback.
  Future<void> start(Future<void> Function() initializePlugin) async {
    if (_started || _disposed) return;
    _started = true;
    final watch = Stopwatch()..start();
    _event('initialize', started: true);
    WidgetsBinding.instance.addObserver(this);
    didChangeAppLifecycleState(
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
    );
    try {
      await initializePlugin();
      if (_disposed || !isCurrent()) return;
      final saved = await readJournal();
      if (_disposed || !isCurrent()) return;
      _journal.addAll(saved);
      // Retract stale slots before observing deliveries, including deleted chats.
      for (final chat in _journal.toList()) {
        await _clear(chat, 'startup', force: true);
      }
      if (_disposed || !isCurrent()) return;
      _taps = tapPayloads.listen(
        (payload) {
          if (payload != null &&
              !_routed.containsValue(payload) &&
              _latest.containsValue(payload)) {
            _enqueue('tap', () => _tap(payload));
          }
        },
        onError: (Object error, StackTrace stack) =>
            _failure('tap_stream', error),
      );
      _subscription = replies.listen(
        (rows) => _enqueue('receive', () => _receive(rows)),
        onError: (Object error, StackTrace stack) => _failure('watch', error),
      );
      _enqueue('privacy', _observePrivacy);
      _event('initialize', elapsed: watch.elapsed);
    } catch (error) {
      _unavailable = true;
      _logger.event(
        error is TimeoutException
            ? LogEvents.apiHermesDesktopNotificationTimedOut
            : LogEvents.apiHermesDesktopNotificationDegraded,
        error: error,
        fields: {
          'operation': LogValue.token('initialize'),
          'reason': LogValue.token('platform_unavailable'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.desktopOperationTimedOut
                : AppErrorCode.desktopOperationFailed,
          ),
        },
      );
    }
  }

  /// Drains accepted work, including plugin calls, for tests and teardown.
  Future<void> flush() => _work;

  void _enqueue(String operation, Future<void> Function() action) {
    _work = _work
        .then((_) async {
          if (!_disposed && isCurrent()) await action();
        })
        .catchError((Object error, StackTrace stack) {
          _failure(operation, error);
        });
  }

  Future<void> _receive(HermesDesktopReplyBatch batch) async {
    _knownChats
      ..clear()
      ..addAll(batch.liveChats);
    _announced.removeWhere((chat, _) => !_knownChats.contains(chat));
    if (batch.baseline) {
      final choice = await visibility();
      for (final chat in _knownChats) {
        // Also reconcile slots posted by versions predating the journal.
        if (choice == NotificationContentVisibility.anonymous ||
            (openChat() == chat && isFocused())) {
          await _clear(chat, 'baseline', force: true);
        }
      }
      _event('baseline');
      return;
    }
    for (final chat in _posted.keys.toList()) {
      if (!_knownChats.contains(chat)) await _clear(chat, 'removed');
    }
    for (final reply in batch.replies) {
      await _deliver(reply);
    }
  }

  Future<void> _deliver(HermesDesktopReply reply) async {
    final chat = reply.conversationId;
    if (_unavailable) return;
    if (_disposed || !isCurrent()) {
      _suppress(chat, 'owner_changed');
      return;
    }
    // Edits and reactions of a message that already alerted stay silent.
    if (reply.bindingId <= (_announced[chat] ?? 0)) {
      _suppress(chat, 'announced');
      return;
    }
    final watch = Stopwatch()..start();
    _event('reply', chat: chat, started: true);
    try {
      final message = await readReply(reply);
      if (_disposed || !isCurrent()) {
        _suppress(chat, 'owner_changed');
        return;
      }
      if (message == null) {
        _suppress(chat, 'missing_message');
        return;
      }
      // This is the Android preview rule, which itself uses ConversationUnread.
      final preview = buildHermesNotificationPreview(
        inboundAssistant: message.inboundAssistant,
        title: message.title,
        text: message.text,
        markdown: message.markdown,
        sender: message.sender,
        promptBody: message.promptBody,
        mediaKind: message.mediaKind,
      );
      if (preview == null) {
        _suppress(chat, 'not_answer');
        return;
      }
      final revision = _privacyRevision;
      final choice = await visibility();
      if (_disposed || !isCurrent()) {
        _suppress(chat, 'owner_changed');
        return;
      }
      if (revision != _privacyRevision) {
        _suppress(chat, 'privacy_changed');
        return;
      }
      if (isFocused() && openChat() == chat) {
        await _clear(chat, 'focused_chat');
        _announce(chat, reply.bindingId);
        _suppress(chat, 'focused_chat');
        return;
      }
      final text = hermesDesktopText(
        preview,
        strings(),
        showContent: choice == NotificationContentVisibility.showContent,
      );
      final payload = message.localMessageId == null
          ? 'chat:$chat'
          : 'chat:$chat:${message.localMessageId}';
      final replaced = _posted.containsKey(chat);
      if (!_journal.contains(chat)) {
        // Never evict an ID until native cancellation succeeds. Persist before
        // show so a crash at any publication boundary remains retractable.
        if (_journal.length >= 128) {
          await _clear(_journal.first, 'journal_capacity', force: true);
          if (_journal.length >= 128) {
            _suppress(chat, 'journal_capacity');
            return;
          }
        }
        final next = {..._journal, chat};
        await writeJournal(next);
        _journal.add(chat);
      }
      if (_disposed || !isCurrent() || revision != _privacyRevision) {
        await _clear(chat, 'owner_or_privacy_changed');
        return;
      }
      try {
        await show((
          id: notificationId(chat),
          title: text.title,
          body: text.body,
          payload: payload,
        ));
      } catch (error) {
        _unavailable = true;
        _logger.event(
          error is TimeoutException
              ? LogEvents.apiHermesDesktopNotificationTimedOut
              : LogEvents.apiHermesDesktopNotificationDegraded,
          error: error,
          fields: {
            'operation': LogValue.token('show'),
            'reason': LogValue.token('platform_unavailable'),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
            'errorCode': LogValue.errorCode(
              error is TimeoutException
                  ? AppErrorCode.desktopOperationTimedOut
                  : AppErrorCode.desktopOperationFailed,
            ),
          },
        );
        return;
      }
      _posted[chat] = payload;
      _latest[chat] = payload;
      _announce(chat, reply.bindingId);
      // A cutover/privacy change during native publication must withdraw it.
      if (_disposed || !isCurrent() || revision != _privacyRevision) {
        await _clear(chat, 'owner_or_privacy_changed');
        return;
      }
      _event(
        replaced ? 'replaced' : 'shown',
        chat: chat,
        elapsed: watch.elapsed,
      );
    } catch (error) {
      _logger.event(
        error is TimeoutException
            ? LogEvents.apiHermesDesktopNotificationTimedOut
            : LogEvents.apiHermesDesktopNotificationFailed,
        error: error,
        fields: {
          'operation': LogValue.token('reply'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.desktopOperationTimedOut
                : AppErrorCode.desktopOperationFailed,
          ),
        },
      );
    }
  }

  /// Same conversation slot as ordinary chat completion, in a disjoint chat.
  static int notificationId(int chat) => 1 + (chat % 0x3fffffff);

  /// Called when the existing router opens a chat, including notification taps.
  void chatOpened(int chat) {
    if (_unavailable) return;
    _enqueue(
      'clear',
      () => _clear(chat, 'opened', force: _knownChats.contains(chat)),
    );
  }

  /// Revoke already shown private text as soon as privacy or lock state changes.
  void privacyChanged() {
    _privacyRevision++;
    _enqueue('privacy', () async {
      for (final chat in {..._posted.keys, ..._journal}.toList()) {
        await _clear(chat, 'privacy_changed');
      }
      await _observePrivacy();
    });
  }

  Future<void> _observePrivacy() async {
    final choice = await visibility();
    if (_disposed || !isCurrent()) return;
    _logger.event(
      LogEvents.apiHermesDesktopNotificationObserved,
      fields: {
        'operation': LogValue.token('privacy'),
        'showContent': LogValue.flag(
          choice == NotificationContentVisibility.showContent,
        ),
      },
    );
  }

  Future<void> _clear(int chat, String reason, {bool force = false}) async {
    if (!_posted.containsKey(chat) && !_journal.contains(chat) && !force) {
      return;
    }
    final watch = Stopwatch()..start();
    _event('clear', chat: chat, started: true);
    try {
      await cancel(notificationId(chat));
      _posted.remove(chat);
      if (_journal.contains(chat)) {
        await writeJournal({..._journal}..remove(chat));
        _journal.remove(chat);
      }
      _event('cleared', chat: chat, reason: reason, elapsed: watch.elapsed);
    } catch (error) {
      _logger.event(
        error is TimeoutException
            ? LogEvents.apiHermesDesktopNotificationTimedOut
            : LogEvents.apiHermesDesktopNotificationFailed,
        error: error,
        fields: {
          'operation': LogValue.token('clear'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.desktopOperationTimedOut
                : AppErrorCode.desktopOperationFailed,
          ),
        },
      );
    }
  }

  Future<void> _tap(String payload) async {
    if (_routed.containsValue(payload)) return;
    final chats = _latest.entries.where((e) => e.value == payload);
    if (chats.isEmpty) return;
    final chat = chats.first.key;
    final watch = Stopwatch()..start();
    _event('tap', chat: chat, started: true);
    // Commit the target before exposing the window's existing route stack.
    await routeTap(payload);
    if (_disposed || !isCurrent()) return;
    await restoreWindow();
    if (_disposed || !isCurrent()) return;
    await _clear(chat, 'tap');
    _routed[chat] = payload;
    _event('tap_routed', chat: chat, elapsed: watch.elapsed);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _logger.event(
      LogEvents.apiHermesDesktopNotificationObserved,
      fields: {
        'operation': LogValue.token('lifecycle'),
        'state': LogValue.token(state.name),
        'simple': LogValue.token(
          state == AppLifecycleState.paused ||
                  state == AppLifecycleState.detached
              ? 'parked'
              : 'kept',
        ),
        'encrypted': LogValue.token('kept'),
      },
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    _privacyRevision++;
    WidgetsBinding.instance.removeObserver(this);
    for (final subscription in [_subscription, _taps]) {
      try {
        await subscription?.cancel();
      } catch (error) {
        _logger.event(
          error is TimeoutException
              ? LogEvents.apiHermesDesktopNotificationTimedOut
              : LogEvents.apiHermesDesktopNotificationFailed,
          error: error,
          fields: {
            'operation': LogValue.token('dispose'),
            'errorCode': LogValue.errorCode(
              error is TimeoutException
                  ? AppErrorCode.desktopOperationTimedOut
                  : AppErrorCode.desktopOperationFailed,
            ),
          },
        );
      }
    }
    await _work;
    for (final chat in {..._posted.keys, ..._journal}.toList()) {
      await _clear(chat, 'disposed');
    }
  }

  void _announce(int chat, int bindingId) {
    final previous = _announced[chat];
    if (previous == null || bindingId > previous) _announced[chat] = bindingId;
  }

  void _suppress(int chat, String reason) =>
      _event('suppressed', chat: chat, reason: reason);

  void _event(
    String operation, {
    int? chat,
    String? reason,
    bool started = false,
    Duration? elapsed,
  }) {
    _logger.event(
      started
          ? LogEvents.apiHermesDesktopNotificationStarted
          : LogEvents.apiHermesDesktopNotificationOk,
      fields: {
        'operation': LogValue.token(operation),
        if (chat != null) 'conversationId': LogValue.count(chat),
        if (reason != null) 'reason': LogValue.token(reason),
        if (elapsed != null) 'elapsedMs': LogValue.elapsed(elapsed),
      },
    );
  }

  void _failure(String operation, Object error) {
    _logger.event(
      error is TimeoutException
          ? LogEvents.apiHermesDesktopNotificationTimedOut
          : LogEvents.apiHermesDesktopNotificationFailed,
      error: error,
      fields: {
        'operation': LogValue.token(operation),
        'errorCode': LogValue.errorCode(
          error is TimeoutException
              ? AppErrorCode.desktopOperationTimedOut
              : AppErrorCode.desktopOperationFailed,
        ),
      },
    );
  }
}
