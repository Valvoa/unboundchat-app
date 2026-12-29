// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../logging/log_fields.dart';
import '../../core/local_data/local_data_identity.dart';
import '../hermes/hermes_e2e_gateway_store.dart';
import '../hermes/hermes_e2e_mailbox.dart';
import '../hermes/hermes_e2e_preview.dart';
import '../hermes/hermes_preview_veto.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import 'device_key_store.dart';
import 'protocol/protocol.dart';
import '../logging/platform_failure_diagnosis.dart';

/// Opens existing keys in an independent Flutter engine (for example an Android
/// WorkManager entry point), without auth refresh, providers, database or UI.
/// The worker must supply its captured local-data identity, not an account ID
/// from an untrusted push. This does not register or schedule a native worker.
/// Platform limits: Android credential-encrypted storage is unavailable before
/// first unlock after boot (Direct Boot posts only a native generic alert). A locked
/// Linux desktop keyring must be unlocked by the session; there is no plaintext
/// fallback. Windows uses the existing per-user credential backend. macOS needs
/// the signed app's keychain entitlement. An iOS Notification Service Extension
/// is a separate native target and cannot call this Dart helper: it still needs
/// a shared Keychain access group, matching entitlements and a native decoder.
/// No extension or live-device validation is claimed by this groundwork.
/// Expired previous seeds are rejected in readers immediately; physical removal
/// waits for the next foreground access. Quiesce jobs before sign-out/wipe;
/// secure deletion cannot recall a secret already in an OS process's memory.
/// Ordinary spawned isolates need BackgroundIsolateBinaryMessenger initialized
/// with the root token by their owner before using platform channels.
Future<DeviceKeyStore> openHeadlessDeviceKeyStore({
  required LocalDataIdentity identity,
  FlutterSecureStorage storage = DeviceKeyStore.platformStorage,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  final store = DeviceKeyStore.reader(identity: identity, storage: storage);
  await store.publicKeys();
  return store;
}

/// Binding keys are separate from the older account-wide device identity.
/// Opening this reader never creates either kind of key.
Future<BindingKeys> openHeadlessBindingKeys({
  required LocalDataIdentity identity,
  required String binding,
  required void Function() requireCurrent,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  final keys = BindingKeys(
    SecureProtocolStore(
      identity: identity,
      binding: binding,
      record: ProtocolRecord.authority,
      requireCurrent: requireCurrent,
    ),
    readOnly: true,
  );
  await keys.publicDevice();
  return keys;
}

/// Native WorkManager starts this entry point after Android's first unlock.
@pragma('vm:entry-point')
Future<void> hermesE2ePreviewMain() async {
  // Headless entrypoints bypass main(); install the same failure diagnosis.
  installPlatformFailureClassifier();
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  await runHermesE2ePreview();
}

/// The native worker owns notification privacy/dismissal guards. This seam
/// returns locally authenticated preview content only over its local channel.
Future<void> runHermesE2ePreview({
  MethodChannel channel = const MethodChannel(
    'com.marko.unboundchat/hermes_e2e_preview',
  ),
  HermesMailboxConnector connect = HermesE2eMailbox.connect,
  AppLogger? logger,
}) async {
  final log = logger ?? AppLogger.instance;
  final watch = Stopwatch()..start();
  log.event(LogEvents.apiE2eWakeStarted);
  Map<String, Object?>? result;
  var outcome = 'network_error';
  HermesMailboxSession? mailbox;
  String? vetoRoot;
  var recover = false;
  try {
    await log.init();
    final job = Map<String, dynamic>.from(
      (await channel.invokeMapMethod<String, dynamic>('job'))!,
    );
    recover = job['recover'] == true;
    vetoRoot = await resolveHermesPreviewVetoRoot();
    if (!await hermesPreviewVetoAllows(vetoRoot)) {
      outcome = 'http_204';
      return;
    }
    final account = job['account'] as String?;
    final identity = account == null
        ? const LocalDataIdentity.guest()
        : LocalDataIdentity.authenticated(account);
    Future<void> requireOwner() async {
      // Read directly: background engines must never run preference migration.
      const FlutterSecureStorage storage = DeviceKeyStore.platformStorage;
      final current = await storage.read(
        key: 'unboundchat.current_local_data_authenticated_user_id_v1',
      );
      if (current != account) protocolFail('recovery_blocked');
    }

    await requireOwner();
    final binding = job['gatewayId'] as String;
    final registry = HermesE2eGatewayStore(
      identity: identity,
      requireCurrent: () {},
    );
    final route = protocolMap((await registry.gateways())[binding]);
    final keys = await openHeadlessBindingKeys(
      identity: identity,
      binding: binding,
      requireCurrent: () {},
    );
    final state = SecureProtocolStore(
      identity: identity,
      binding: binding,
      requireCurrent: () {},
    );
    final snapshot = await state.readSnapshot();
    final device = await keys.publicDevice();
    mailbox = await connect(
      url: route['url'] as String,
      binding: binding,
      endpoint: device['id'] as String,
      sign: keys.sign,
      epoch: snapshot['list']['body']['epoch'] as int,
      routing: route['routing'] as String,
    );
    final recovered = <String, Map<String, Object?>>{};
    final preview = await bounded(
      HermesE2ePreviewReader(state: state, keys: keys).fetch(
        mailbox,
        eventId: !recover && job['device'] == null
            ? job['eventId'] as String
            : null,
        channelId: !recover && job['device'] == null
            ? job['channelId'] as String
            : null,
        cursor: !recover && job['device'] != null ? job['cursor'] as int : null,
        epoch: job['epoch'] as int?,
        endpoint: job['device'] as String?,
        pending: !recover
            ? null
            : (event, sequence, candidate) {
                final channel =
                    (event['conversationId'] ?? event['channelId']) as String;
                recovered[channel] = {
                  'gatewayId': binding,
                  'channelId': channel,
                  'eventId': event['eventId'],
                  'cursor': sequence,
                  'device': device['id'],
                  'epoch': snapshot['list']['body']['epoch'],
                  'eventClass': candidate.eventClass,
                  'title': candidate.title,
                  'sender': candidate.sender,
                  if (candidate.text != null) 'text': candidate.text,
                  if (candidate.mediaKind != null)
                    'mediaKind': candidate.mediaKind,
                };
              },
        mayShowContent: () => true,
      ),
      within: const Duration(seconds: 18),
      onTimeout: LogEvents.apiE2eWakeTimedOut,
    );
    await requireOwner();
    outcome = preview == null && recovered.isEmpty ? 'http_204' : 'shown';
    final count = recovered.length + (preview == null ? 0 : 1);
    log.event(
      count == 0 ? LogEvents.apiE2eWakeDegraded : LogEvents.apiE2eWakeFetchedOk,
      fields: {
        'count': LogValue.count(count),
        'binding': LogValue.ref(LogRef.gateway(binding)),
        'durationMs': LogValue.elapsed(watch.elapsed),
        if (count == 0) ...{
          'errorRuntimeType': LogValue.errorType(const FormatException()),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eWakeFailed),
        },
      },
    );
    if (recover) {
      result = {'recovered': recovered.values.toList()};
    } else if (preview != null) {
      result = {
        'gatewayId': binding,
        'channelId': job['channelId'],
        'eventId': job['eventId'],
        'eventClass': preview.eventClass,
        'title': preview.title,
        'sender': preview.sender,
        if (preview.text != null) 'text': preview.text,
        if (preview.mediaKind != null) 'mediaKind': preview.mediaKind,
      };
    }
  } on TimeoutException catch (error) {
    outcome = 'timeout';
    log.event(
      LogEvents.apiE2eWakeTimedOut,
      fields: {
        'operation': LogValue.token('fetch'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.e2eWakeFailed),
      },
    );
  } on Object catch (error) {
    log.event(
      LogEvents.apiE2eWakeFailed,
      fields: {
        'operation': LogValue.token('fetch'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.e2eWakeFailed),
      },
    );
  } finally {
    try {
      await mailbox?.close();
    } on Object catch (error) {
      log.event(
        error is TimeoutException
            ? LogEvents.apiE2eWakeTimedOut
            : LogEvents.apiE2eWakeFailed,
        fields: {
          'operation': LogValue.token('close'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eWakeFailed),
        },
      );
    }
    await _completePreview(log, channel, vetoRoot, recover, outcome, result);
  }
}

Future<void> _completePreview(
  AppLogger log,
  MethodChannel channel,
  String? vetoRoot,
  bool recover,
  String outcome,
  Map<String, Object?>? result,
) async {
  // The native engine can be destroyed as soon as complete returns. Drain
  // diagnostic appends before that reply; handoff still does not mean display.
  log.event(
    LogEvents.apiE2eWakeNotificationProgress,
    fields: {'count': LogValue.count(result == null ? 0 : 1)},
  );
  await _flushPreviewLogs(log);
  try {
    if (!await hermesPreviewVetoAllows(vetoRoot)) {
      outcome = 'http_204';
      result = recover ? {'recovered': const <Object>[]} : null;
    }
    await channel.invokeMethod<void>('complete', {
      'outcome': outcome,
      'preview': result,
    });
  } on Object catch (error) {
    log.event(
      error is TimeoutException
          ? LogEvents.apiE2eWakeTimedOut
          : LogEvents.apiE2eWakeFailed,
      fields: {
        'operation': LogValue.token('notification_handoff'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.e2eWakeFailed),
      },
    );
    await _flushPreviewLogs(log);
  }
}

Future<void> _flushPreviewLogs(AppLogger log) async {
  try {
    await log.runSerializedLogFileOperation((_) async {});
  } on Object catch (error) {
    // Diagnostics cannot prevent a locally decrypted notification handoff.
    log.event(
      LogEvents.apiE2eWakeFailed,
      fields: {
        'operation': LogValue.token('diagnostics'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.e2eWakeFailed),
      },
    );
  }
}
