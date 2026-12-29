// SPDX-License-Identifier: MIT
import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_mailbox.dart';
import 'hermes_push_coordinator.dart' show HermesE2eNavigationTarget;
import '../../core/errors/exceptions.dart';
import '../notifications/server_alert_notification.dart';
import 'dart:async';
import '../../features/chat/domain/hermes_notification_preview.dart';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:uuid/uuid.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

import 'hermes_relay_client.dart';
import 'hermes_push_signal.dart';
import 'hermes_relay_session.dart';
import 'hermes_preview_outcome_log.dart';
import 'hermes_native_wake_log.dart';

export 'hermes_relay_client.dart' show HermesPushProvider, HermesPushToken;

const String hermesAndroidFcmMethodChannelName =
    'com.marko.unboundchat/hermes_fcm/methods';
const String hermesAndroidFcmEventChannelName =
    'com.marko.unboundchat/hermes_fcm/events';

const int _maximumRelayIdCharacters = 200;
final RegExp _firebaseInstallationId = RegExp(r'^[cdef][A-Za-z0-9_-]{21}$');

abstract interface class HermesAndroidFcmPlatform {
  Stream<Object?> get events;

  Future<Object?> invokeMethod(String method, [Object? arguments]);

  Future<void> dispose();
}

/// Android method- and event-channel implementation for Hermes FCM signals.
final class MethodChannelHermesAndroidFcmPlatform
    implements HermesAndroidFcmPlatform {
  const MethodChannelHermesAndroidFcmPlatform({
    MethodChannel methodChannel = const MethodChannel(
      hermesAndroidFcmMethodChannelName,
    ),
    EventChannel eventChannel = const EventChannel(
      hermesAndroidFcmEventChannelName,
    ),
  }) : _methodChannel = methodChannel,
       _eventChannel = eventChannel;

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;

  @override
  Stream<Object?> get events => _eventChannel.receiveBroadcastStream();

  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) =>
      _methodChannel.invokeMethod<Object?>(method, arguments);

  @override
  Future<void> dispose() async {}
}

typedef HermesAndroidFcmSignalKind = HermesPushSignalKind;
typedef HermesAndroidFcmSignal = HermesPushSignal;

/// Base event emitted by the shared Android FCM bridge.
sealed class HermesAndroidFcmEvent {
  const HermesAndroidFcmEvent();
}

/// Reports the current Firebase installation identifier or its removal.
final class HermesAndroidFcmTokenEvent extends HermesAndroidFcmEvent {
  const HermesAndroidFcmTokenEvent(this.installationId);

  final String? installationId;
}

/// Wraps a validated native wake, tap, or resync signal.
final class HermesAndroidFcmSignalEvent extends HermesAndroidFcmEvent {
  const HermesAndroidFcmSignalEvent(this.signal);

  final HermesAndroidFcmSignal signal;
}

/// Captured authority for one ready local partition's native previews.
final class HermesPreviewOwner {
  HermesPreviewOwner._(this._account, this._partition)
    : _lifetime = const Uuid().v4();

  final String? _account;
  final Object _partition;
  final String _lifetime;
}

/// A reversible preparation can rearm only the lifetime it closed.
final class HermesPreviewDeparture {
  const HermesPreviewDeparture(this.closed, this.rearm);

  final Future<void> closed;
  final void Function() rearm;
}

/// One shared subscription to the Android event channel.
final class HermesAndroidFcmBridge with WidgetsBindingObserver {
  HermesAndroidFcmBridge({
    this.serverAlerts,
    HermesAndroidFcmPlatform platform =
        const MethodChannelHermesAndroidFcmPlatform(),
    bool observePreviewOutcomesForTesting = false,
  }) : _platform = platform,
       _nativePreviewSupported =
           !kIsWeb &&
           defaultTargetPlatform == TargetPlatform.android &&
           (platform is MethodChannelHermesAndroidFcmPlatform ||
               observePreviewOutcomesForTesting) {
    if (_nativePreviewSupported) {
      WidgetsFlutterBinding.ensureInitialized().addObserver(this);
    }
    _platformSubscription = platform.events.listen(
      _onPlatformEvent,
      onError: _eventController.addError,
    );
    outcomeDrain = _nativePreviewSupported
        ? drainPreviewOutcomes()
        : Future<void>.value();
    if (_nativePreviewSupported) unawaited(outcomeDrain);
  }

  final ServerAlertNotificationHandler? serverAlerts;
  final HermesAndroidFcmPlatform _platform;
  final bool _nativePreviewSupported;
  final StreamController<HermesAndroidFcmEvent> _eventController =
      StreamController<HermesAndroidFcmEvent>.broadcast(sync: true);
  late final StreamSubscription<Object?> _platformSubscription;

  /// The current start or resume drain, exposed for callers that need ordering.
  late Future<void> outcomeDrain;
  bool _disposed = false;
  void Function(String)? _remintHandler;
  final Set<String> _pendingRemints = {};

  /// Delivers native credential refresh requests after registration is ready.
  void setPreviewRemintHandler(void Function(String)? handler) {
    _remintHandler = handler;
    if (handler == null) return;
    for (final gateway in _pendingRemints.toList()) {
      _pendingRemints.remove(gateway);
      handler(gateway);
    }
    if (_nativePreviewSupported) {
      outcomeDrain = drainPreviewOutcomes();
      unawaited(outcomeDrain);
    }
  }

  Stream<HermesAndroidFcmEvent> get events => _eventController.stream;

  Stream<HermesAndroidFcmSignal> get signals => events
      .where((event) => event is HermesAndroidFcmSignalEvent)
      .cast<HermesAndroidFcmSignalEvent>()
      .map((event) => event.signal);

  Future<String?> currentInstallationId() => _platform
      .invokeMethod('currentInstallationId')
      .then<String?>(
        _validInstallationId,
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.syncHermesSessionTimedOut
                : LogEvents.syncHermesSessionDegraded,
            fields: {
              ...asyncFailureFields(
                error,
                source: 'hermes_android_fcm',
                operation: 'current_installation_id',
                category: 'sync',
              ),
              // Keeps the native fcm_* reason; the sync fallback alone was
              // unknown_sync for every push failure.
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.hermesPushUnavailable,
              ),
            },
          );

          if (error is MissingPluginException) {
            return null;
          }
          Error.throwWithStackTrace(error, stackTrace);
        },
      );

  Future<List<HermesAndroidFcmSignal>> pendingSignals() => _platform
      .invokeMethod('pendingSignals')
      .then<List<HermesAndroidFcmSignal>>(
        (value) {
          if (value is! List<Object?>) return const [];
          final signals = value
              .map(HermesAndroidFcmSignal.fromPlatform)
              .whereType<HermesAndroidFcmSignal>()
              .toList(growable: false);
          if (signals.length != value.length) {
            AppLogger.instance.event(
              LogEvents.apiAgentNotificationRouteDegraded,
              releaseVisible: true,
              fields: {
                'reason': LogValue.token('invalid_native_signal'),
                'retained': LogValue.flag(true),
                'count': LogValue.count(value.length - signals.length),
                'errorRuntimeType': LogValue.errorType(const FormatException()),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.agentNotificationTargetUnavailable,
                ),
              },
            );
          }
          return List.unmodifiable(signals);
        },
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.syncHermesSessionTimedOut
                : LogEvents.syncHermesSessionDegraded,
            fields: {
              ...asyncFailureFields(
                error,
                source: 'hermes_android_fcm',
                operation: 'pending_signals',
                category: 'sync',
              ),
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.hermesPushUnavailable,
              ),
            },
          );

          if (error is MissingPluginException || error is PlatformException) {
            return const <HermesAndroidFcmSignal>[];
          }
          Error.throwWithStackTrace(error, stackTrace);
        },
      );

  /// Moves prior native preview attempts into the app diagnostics on start and resume.
  Future<void> drainPreviewOutcomes() async {
    try {
      final records = await _platform.invokeMethod('drainPreviewOutcomes');
      const HermesPreviewOutcomeLog().record(records);
      recordHermesNativeWakeCounters(records);
      if (records is List<Object?>) {
        for (final record in records.whereType<Map<Object?, Object?>>()) {
          final reason = record['reason'];
          if (record['outcome'] != 'native_wake' ||
              (reason != 'tap_persisted' &&
                  reason != 'tap_persistence_failed')) {
            continue;
          }
          AppLogger.instance.event(
            reason == 'tap_persisted'
                ? LogEvents.apiE2eNativeWakeOk
                : LogEvents.apiE2eNativeWakeDegraded,
            releaseVisible: true,
            fields: {
              'reason': LogValue.token(reason as String),
              'persisted': LogValue.flag(reason == 'tap_persisted'),
              if (reason == 'tap_persistence_failed') ...{
                'errorRuntimeType': LogValue.errorType(
                  StateError('native_tap'),
                ),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.agentNotificationTargetUnavailable,
                ),
              },
            },
          );
        }
      }
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesPreviewOutcomeFailed,
        fields: {
          'outcome': LogValue.token('drain_failed'),
          'reason': LogValue.errorType(error),
        },
      );
    }
    // Leave the native flag durable until the gateway owner can handle it.
    if (_remintHandler == null) return;
    try {
      final requests = await _platform.invokeMethod(
        'drainPreviewRemintRequests',
      );
      if (requests is! List<Object?>) return;
      for (final raw in requests.take(50)) {
        final gateway = _validId(raw);
        if (gateway == null) continue;
        final handler = _remintHandler;
        if (handler == null) {
          _pendingRemints.add(gateway);
        } else {
          handler(gateway);
        }
      }
    } on MissingPluginException {
      // Older Android builds have no request drain.
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      return;
    } on PlatformException catch (error) {
      if (error.code == 'notImplemented') return;
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesPreviewDegraded,
        fields: {'reason': LogValue.errorType(error)},
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !_disposed &&
        _nativePreviewSupported) {
      outcomeDrain = drainPreviewOutcomes();
      unawaited(outcomeDrain);
    }
  }

  Future<void> acknowledge(HermesAndroidFcmSignal signal) async {
    await _platform.invokeMethod('acknowledgeSignal', signal.toPlatformMap());
  }

  /// Content crosses only this local channel, never the FCM signal map.
  Future<void> showPreview(
    HermesAndroidFcmSignal signal,
    HermesNotificationPreview preview,
  ) => _previewMethod('showPreview', {
    'gatewayId': signal.gatewayId!,
    'channelId': signal.channelId!,
    'eventId': signal.eventId!,
    'eventClass': preview.eventClass,
    'title': preview.title,
    'sender': preview.sender,
    if (preview.text != null) 'text': preview.text,
    if (preview.mediaKind != null) 'mediaKind': preview.mediaKind,
  });

  Future<void> setPreviewCredential({
    required String gatewayId,
    required String deviceId,
    required HermesPreviewCredential credential,
    required String relayOrigin,
    HermesPreviewOwner? owner,
  }) {
    if (owner != null &&
        (!identical(_admittedPreviewOwner, owner) ||
            !identical(_previewOwner, owner) ||
            _previewOwnerRetired)) {
      return Future<void>.value();
    }
    return _previewMethod('setPreviewCredential', {
      'gatewayId': gatewayId,
      'deviceId': deviceId,
      'credential': credential.credential,
      'expiresAt': credential.expiresAt,
      'relayOrigin': relayOrigin,
      if (owner != null) 'account': owner._account,
      if (owner != null) 'ownerLifetime': owner._lifetime,
    });
  }

  HermesPreviewOwner? _previewOwner;
  HermesPreviewOwner? _admittedPreviewOwner;
  String? _retiredPreviewAccount;
  bool _previewOwnerRetired = false;
  Object? _previewDepartureGroup;
  bool _previewAdmissionSettled = false;
  int _previewAdmissionRevision = 0;

  /// Native success is returned only after the exact admission has persisted.
  Future<HermesPreviewOwner?> admitPreviewOwner({
    required String? account,
    required Object partition,
    required bool enabled,
    required bool terminal,
    required int revision,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return null;
    final prior = _previewOwner;
    if (!terminal &&
        previewAccountRetired(account) &&
        prior?._partition == partition) {
      return null;
    }
    final owner =
        prior != null &&
            prior._account == account &&
            prior._partition == partition &&
            !_previewOwnerRetired
        ? prior
        : HermesPreviewOwner._(account, partition);
    _previewOwner = owner;
    _previewOwnerRetired = false;
    _retiredPreviewAccount = null;
    _previewDepartureGroup = null;
    _previewAdmissionRevision = revision;
    _previewAdmissionSettled = false;
    try {
      final reply = await _platform.invokeMethod('setE2ePreviewContext', {
        'account': account,
        'gateways': const <String>[],
        'enabled': enabled,
        'ownerLifetime': owner._lifetime,
        'terminal': terminal,
      });
      if (_disposed ||
          _previewOwnerRetired ||
          !identical(_previewOwner, owner) ||
          _previewAdmissionRevision != revision ||
          !isCurrent() ||
          reply is! Map ||
          reply.length != 3 ||
          reply['ownerLifetime'] != owner._lifetime ||
          reply['enabled'] != enabled ||
          reply['terminal'] != terminal) {
        return null;
      }
      _previewAdmissionSettled = true;
      return _admittedPreviewOwner = owner;
    } on Object {
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      return null;
    }
  }

  bool previewAccountRetired(String? account) =>
      _previewOwnerRetired && _retiredPreviewAccount == account;

  /// Native receives only pinned gateway IDs and the captured local owner.
  Future<void> setE2ePreviewContext({
    required HermesPreviewOwner owner,
    required List<String> gateways,
    required bool enabled,
  }) {
    if (!identical(_admittedPreviewOwner, owner) ||
        !identical(_previewOwner, owner) ||
        _previewOwnerRetired) {
      return Future<void>.value();
    }
    return _previewMethod('setE2ePreviewContext', {
      'account': owner._account,
      'gateways': gateways,
      'enabled': enabled,
      'ownerLifetime': owner._lifetime,
    });
  }

  Future<void> setPreviewAccount(String? account) =>
      _previewMethod('setPreviewAccount', {'account': account});

  Future<void> clearPreviewCredential({String? gatewayId}) =>
      _previewMethod('clearPreviewCredential', {'gatewayId': ?gatewayId});

  Future<void> setPreviewEnabled(bool enabled, {bool? devicePreviewsEnabled}) =>
      _previewMethod('setPreviewEnabled', {
        'enabled': enabled,
        'devicePreviewsEnabled': ?devicePreviewsEnabled,
      });

  /// Fence synchronously and let the native close settle independently.
  HermesPreviewDeparture closePreviewOwner(String account, {Object? group}) {
    final owner = _previewOwner;
    if (!_previewOwnerRetired) {
      _previewDepartureGroup =
          !_disposed &&
              _previewAdmissionSettled &&
              owner?._account == account &&
              identical(owner, _admittedPreviewOwner)
          ? group
          : null;
    } else if (_retiredPreviewAccount != account ||
        _previewDepartureGroup != group) {
      _previewDepartureGroup = null;
    }
    _previewOwnerRetired = true;
    _retiredPreviewAccount = account;
    final closed = _previewMethod('clearPreviewCredential', {
      'departure': true,
      'account': account,
      'ownerLifetime': owner?._lifetime,
    }, failureReason: 'departure_close_failed');
    return HermesPreviewDeparture(closed, () {
      if (_disposed ||
          !identical(owner, _previewOwner) ||
          !previewAccountRetired(account)) {
        return;
      }
      rearmRetainedPreviewOwner(account);
    });
  }

  /// Consume a group-owned retirement for the exact admitted lifetime.
  bool rearmPreviewDeparture(
    String account,
    Object group,
    Object partition,
    HermesPreviewOwner owner,
  ) {
    if (_previewDepartureGroup != group) return false;
    _previewDepartureGroup = null;
    if (_disposed ||
        !previewAccountRetired(account) ||
        !identical(_previewOwner, owner) ||
        owner._partition != partition) {
      return false;
    }
    rearmRetainedPreviewOwner(account);
    return true;
  }

  /// Reconciliation can rearm a retained ready owner under a fresh lifetime.
  void rearmRetainedPreviewOwner(String account) {
    if (!previewAccountRetired(account)) return;
    _previewOwnerRetired = false;
    _retiredPreviewAccount = null;
    _previewOwner = null;
    _previewDepartureGroup = null;
  }

  // Startup and steady-state mirrors dispatch without a timer.
  Future<void> _previewMethod(
    String method,
    Object arguments, {
    String? failureReason,
  }) async {
    try {
      await _platform.invokeMethod(method, arguments);
    } on Object catch (error) {
      if (failureReason == null &&
          (error is MissingPluginException ||
              error is PlatformException && error.code == 'notImplemented')) {
        return;
      }
      AppLogger.instance.event(
        LogEvents.apiHermesPreviewDegraded,
        fields: {
          if (failureReason != null) 'reason': LogValue.token(failureReason),
        },
      );
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _remintHandler = null;
    _pendingRemints.clear();
    if (_nativePreviewSupported) WidgetsBinding.instance.removeObserver(this);
    await _platformSubscription.cancel();
    await _eventController.close();
    await _platform.dispose();
  }

  void _onPlatformEvent(Object? value) {
    if (!_disposed && ServerAlertSignal.fromPush(value) != null) {
      final handler = serverAlerts;
      if (handler != null) {
        unawaited(handler.handle(value));
      } else {
        AppLogger.instance.event(
          LogEvents.apiServerAlertBlocked,
          fields: {
            'operation': LogValue.token('missing_display_owner'),
            'errorRuntimeType': LogValue.errorType(
              StateError('server_alert_owner'),
            ),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
      }
      return;
    }
    if (_disposed) return;
    final map = _stringKeyedMap(value);
    if (map == null) return;
    switch (map['type']) {
      case 'registered':
        final installationId = _validInstallationId(map['installation_id']);
        if (installationId != null && map.length == 2) {
          _eventController.add(HermesAndroidFcmTokenEvent(installationId));
        }
      case 'unregistered':
        if (map.length == 1) {
          _eventController.add(const HermesAndroidFcmTokenEvent(null));
        }
      default:
        final signal = HermesAndroidFcmSignal.fromPlatform(map);
        if (signal != null) {
          _eventController.add(HermesAndroidFcmSignalEvent(signal));
        }
    }
  }
}

/// Supplies Firebase installation identifiers to encrypted push registration.
final class HermesAndroidFcmPushTokenSource implements HermesPushTokenSource {
  const HermesAndroidFcmPushTokenSource(this._bridge);

  final HermesAndroidFcmBridge _bridge;

  @override
  Future<HermesPushToken?> currentToken() async {
    final installationId = await _bridge.currentInstallationId();
    return installationId == null
        ? null
        : HermesPushToken(HermesPushProvider.fcm, installationId);
  }

  @override
  Stream<HermesPushToken?> get tokenChanges => _bridge.events
      .where((event) => event is HermesAndroidFcmTokenEvent)
      .cast<HermesAndroidFcmTokenEvent>()
      .map(
        (event) => event.installationId == null
            ? null
            : HermesPushToken(HermesPushProvider.fcm, event.installationId!),
      );
}

Map<String, Object?>? _stringKeyedMap(Object? value) {
  if (value is! Map<Object?, Object?>) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) return null;
    result[entry.key! as String] = entry.value;
  }
  return result;
}

String? _validId(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.runes.length > _maximumRelayIdCharacters) {
    return null;
  }
  return value;
}

String? _validInstallationId(Object? value) {
  if (value is! String || !_firebaseInstallationId.hasMatch(value)) {
    return null;
  }
  return value;
}

/// Fire-and-forget form of [setHermesNotificationStrings] for call sites in
/// `build`.
///
/// No timeout wrapper on purpose: the native side answers a method-channel
/// call at once, and a timeout timer armed from `build` would outlive a widget
/// test that never pumps again. A failure is logged, never thrown.
void publishHermesNotificationStrings({
  required String newMessage,
  required String needsInput,
  required String channelName,
  required String channelDescription,
  required HermesNotificationMediaLabels mediaLabels,
}) {
  unawaited(
    setHermesNotificationStrings(
      newMessage: newMessage,
      needsInput: needsInput,
      channelName: channelName,
      channelDescription: channelDescription,
      mediaLabels: mediaLabels,
    ).catchError((Object error, StackTrace stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiNotificationStringsDegraded,
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );
}

/// Translated preview lines for a media-only reply, keyed natively by the
/// relay's media kind. Without them Android keeps the generic alert line.
class HermesNotificationMediaLabels {
  const HermesNotificationMediaLabels({
    required this.image,
    required this.video,
    required this.audio,
    required this.voice,
    required this.document,
  });

  final String image;
  final String video;
  final String audio;
  final String voice;
  final String document;
}

/// Sends static translated UI copy only; never conversation or message data.
Future<void> setHermesNotificationStrings({
  required String newMessage,
  required String needsInput,
  required String channelName,
  required String channelDescription,
  required HermesNotificationMediaLabels mediaLabels,
  HermesAndroidFcmPlatform platform =
      const MethodChannelHermesAndroidFcmPlatform(),
}) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  // The native contract accepts either all media keys or none of them.
  final strings = {
    'new_message': newMessage,
    'needs_input': needsInput,
    'channel_name': channelName,
    'channel_description': channelDescription,
    'media_image': mediaLabels.image,
    'media_video': mediaLabels.video,
    'media_audio': mediaLabels.audio,
    'media_voice': mediaLabels.voice,
    'media_document': mediaLabels.document,
  };
  if (strings.values.any((text) => text.length > 120)) {
    throw ArgumentError('Notification UI copy exceeds the native limit');
  }
  try {
    await platform.invokeMethod('setNotificationStrings', strings);
  } on MissingPluginException {
    // Older installed native builds do not implement this optional method.
    AppLogger.instance.event(LogEvents.uiNotificationStringsTrace);
  } on PlatformException catch (error) {
    if (error.code != 'notImplemented') rethrow;
    AppLogger.instance.event(LogEvents.uiNotificationStringsTrace);
  }
}

/// A separate read-only mailbox fetch authenticates the hinted envelope even
/// after foreground apply has removed it from the inbox. It never ACKs or moves
/// replay state; ordinary answer/approval events cannot become desktop help.
Future<bool> authenticatedDesktopNotification({
  required HermesPushSignal signal,
  required ProtocolClient protocol,
  required HermesMailboxSession mailbox,
}) async {
  final parts = signal.eventId!.split(':');
  final state = await protocol.store.readSnapshot();
  final list = protocolMap(state['list']);
  if (parts[1] != protocol.endpoint ||
      int.parse(parts[2]) != list['body']['epoch']) {
    return false;
  }
  final sender = list['body']['connector']['id'];
  mailbox.send({
    'type': 'fetch',
    'epoch': list['body']['epoch'],
    'sender': sender,
    'after': signal.cursor! - 1,
    'limit': 1,
  });
  final frame = await mailbox.next();
  exact(frame, ['type', 'envelopes', 'more']);
  if (frame['type'] != 'batch' ||
      frame['envelopes'] is! List ||
      frame['envelopes'].length > 1 ||
      frame['more'] is! bool) {
    protocolFail('invalid_shape');
  }
  if (frame['envelopes'].isEmpty) return false;
  final envelope = protocolMap(frame['envelopes'].single);
  final payload = protocolMap(
    await openEnvelope(
      envelope,
      protocol.endpoint,
      protocol.keys == null
          ? protocol.recipientKey
          : await protocol.keys!.recipient(),
      list,
    ),
  );
  final header = protocolMap(envelope['header']);
  if (header['sender'] != sender ||
      header['epoch'] != list['body']['epoch'] ||
      header['seq'] != signal.cursor) {
    protocolFail('forbidden');
  }
  protocol.validatePayload(payload, sender as String);
  final latest = await protocol.store.readSnapshot();
  if (latest['listHash'] != state['listHash']) return false;
  return header['notify_class'] == 'attention' &&
      payload['operation'] == 'live' &&
      payload['body']['type'] == 'live' &&
      payload['body']['event']['type'] == 'transient_status_reset';
}

/// Catch-up may outlive the interaction budget; only this returned target can
/// navigate, and the coordinator rechecks its partition/lock fence first.
Future<HermesE2eNavigationTarget> resolveHermesE2eNotification({
  required HermesPushSignal signal,
  required ProtocolClient protocol,
  required Future<void> Function() catchUp,
  required Future<int?> Function() latestConversation,
  required Future<bool> Function() isDesktopAttention,
  required bool Function() isCurrent,
}) async {
  final watch = Stopwatch()..start();
  final desktop = await boundedOr(
    isDesktopAttention(),
    fallback: false,
    within: InteractionBudgets.storage,
    onFailure: LogEvents.apiAgentNotificationRouteDegraded,
    fields: {
      'reason': LogValue.token('attention_lookup_unavailable'),
      'errorCode': LogValue.errorCode(
        AppErrorCode.agentNotificationTargetUnavailable,
      ),
    },
  );
  await boundedOr(
    Future<void>.sync(() async {
      while (isCurrent()) {
        await catchUp();
        final state = await protocol.store.readSnapshot();
        final sender = state['list']['body']['connector']['id'];
        final parts = signal.eventId!.split(':');
        if (int.parse(parts[2]) != state['list']['body']['epoch']) break;
        final applied =
            (state['streams']?[sender]?['through'] as int? ?? 0) >=
                signal.cursor! &&
            !(state['inbox'] as List? ?? []).any(
              (row) =>
                  row['envelope']['header']['sender'] == sender &&
                  row['envelope']['header']['seq'] <= signal.cursor!,
            );
        if (applied || watch.elapsed >= InteractionBudgets.network) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }),
    fallback: null,
    within: InteractionBudgets.network,
    onFailure: LogEvents.apiAgentNotificationRouteDegraded,
    fields: {
      'reason': LogValue.token('catch_up_unavailable'),
      'retained': LogValue.flag(true),
      'errorCode': LogValue.errorCode(
        AppErrorCode.agentNotificationTargetUnavailable,
      ),
    },
  );
  final id = await latestConversation();
  return (
    conversationId: id,
    desktopAttention: desktop,
    failureCode: id == null && !desktop
        ? AppErrorCode.agentNotificationTargetUnavailable
        : null,
    isCurrent: isCurrent,
  );
}
