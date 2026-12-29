// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show Platform;

import 'package:drift/drift.dart' show innerJoin;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/e2e/data/e2e_gateway_providers.dart';
import '../../features/e2e/data/e2e_runtime_provider.dart';
import '../hermes/hermes_relay_providers.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_background_send.dart';

const hermesBackgroundSendChannel = MethodChannel(
  'com.marko.unboundchat/hermes_background_send',
);

/// Tests can drive the Android/iOS protocol without native plugins.
final hermesBackgroundSendPlatformProvider = Provider<TargetPlatform?>(
  (_) => null,
);

final hermesBackgroundSendLoggerProvider = Provider<AppLogger>(
  (_) => AppLogger.instance,
);

/// The data kernel receives only a reservation function, never platform I/O.
final hermesOutboxWakeReservationProvider =
    Provider<Future<void Function()> Function()?>((ref) {
      if (!Platform.isAndroid) return null;
      return ref.watch(hermesBackgroundSendProvider).reserve;
    });

/// WorkManager and an Activity borrow the SAME process-owned graph. Never open
/// a second mutable protocol store/DB or restore competing rotating sessions.
final Provider<HermesBackgroundSend>
hermesBackgroundSendProvider = Provider<HermesBackgroundSend>((ref) {
  final logger = ref.watch(hermesBackgroundSendLoggerProvider);
  final owner = HermesBackgroundSend(
    logger: logger,
    schedule: () => hermesBackgroundSendChannel.invokeMethod<void>('schedule'),
  );
  final target = ref.watch(hermesBackgroundSendPlatformProvider);
  final android = target == null
      ? Platform.isAndroid
      : target == TargetPlatform.android;
  final ios = target == null ? Platform.isIOS : target == TargetPlatform.iOS;
  if (!android && !ios) return owner;

  void waiting(String reason, int count) {
    logger.event(
      LogEvents.syncHermesOutboxForegroundBlocked,
      fields: {
        'reason': LogValue.token(reason),
        'count': LogValue.count(count),
        'errorCode': LogValue.errorCode(AppErrorCode.hermesForegroundRequired),
        'errorRuntimeType': LogValue.errorType(StateError(reason)),
      },
    );
  }

  Future<({int count, Set<String> gateways})> pending() async {
    final db = ref.read(databaseProvider);
    final outbox = db.hermesOutboxItems;
    final messages = db.hermesMessageBindings;
    final channels = db.hermesChannelBindings;
    final gateways = db.hermesGatewayAccounts;
    final query = db.select(outbox).join([
      innerJoin(messages, messages.id.equalsExp(outbox.messageBindingId)),
      innerJoin(channels, channels.id.equalsExp(messages.channelBindingId)),
      innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId)),
    ])..addColumns([gateways.gatewayId]);
    final rows = await query.get();
    final automatic = rows.where(
      (row) => const {
        HermesOutboxState.queued,
        HermesOutboxState.attempting,
        HermesOutboxState.backoff,
      }.contains(row.readTable(outbox).state),
    );
    for (final row in rows) {
      if (row.readTable(outbox).state == HermesOutboxState.needsReview) {
        waiting(
          row.readTable(outbox).reasonCode?.name ?? 'outbox_review_required',
          1,
        );
      }
    }
    return (
      count: automatic.length,
      gateways: {for (final row in automatic) row.read(gateways.gatewayId)!},
    );
  }

  Future<bool> drain() async {
    final identity = ref.read(localDataIdentityProvider);
    final watch = Stopwatch()..start();
    ProviderSubscription<AsyncValue<Object?>>? sessionHold;
    Object? drivenSession;
    try {
      // Each transport keeps its deadlines, backoff, readiness checks, UUIDs
      // and attempt fences. Exhausting a wake is UNKNOWN; native work retries.
      while (ref.mounted && ref.read(localDataIdentityProvider) == identity) {
        if (ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
          waiting('partition_not_ready', 0);
          throw StateError('partition_not_ready');
        }
        final snapshot = await pending();
        if (snapshot.count == 0 && !owner.admitting) return true;
        if (watch.elapsed >= const Duration(minutes: 2)) return false;
        if (snapshot.count > 0) {
          final routes = await ref.read(hermesE2eGatewaysProvider.future);
          if (snapshot.gateways.any(routes.containsKey)) {
            final runtime = await ref.read(hermesE2eRuntimeProvider.future);
            await runtime.tick();
          }
          if (snapshot.gateways.any((id) => !routes.containsKey(id))) {
            sessionHold ??= ref.listen(hermesRelaySessionProvider, (_, _) {});
            final session = await ref.read(hermesRelaySessionProvider.future);
            if (session != null && !identical(drivenSession, session)) {
              drivenSession = session;
              // Kick once; its existing outbox timers own retry deadlines.
              await session.synchronizeNow(backgroundDrain: true);
            } else if (session == null) {
              waiting('relay_auth_or_network_unavailable', snapshot.count);
            }
          }
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      waiting('identity_changed', 0);
      throw StateError('identity_changed');
    } finally {
      sessionHold?.close();
    }
  }

  if (android) {
    hermesBackgroundSendChannel.setMethodCallHandler((call) async {
      if (call.method != 'drain') throw MissingPluginException();
      final settled = await owner.run(drain);
      // A native worker may release its final engine claim on this reply.
      try {
        await logger.runSerializedLogFileOperation((_) async {});
      } on Object catch (error) {
        logger.event(
          LogEvents.syncHermesBackgroundSendFailed,
          fields: {
            'phase': LogValue.token('diagnostics_flush'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.hermesBackgroundSendFailed,
            ),
          },
        );
        return false;
      }
      return settled;
    });
    ref.onDispose(() => hermesBackgroundSendChannel.setMethodCallHandler(null));
  }

  final lifecycle = AppLifecycleListener(
    onStateChange: (state) {
      if (state != AppLifecycleState.paused &&
          state != AppLifecycleState.detached) {
        return;
      }
      unawaited(() async {
        try {
          if (ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
            waiting('partition_not_ready', 0);
            return;
          }
          final count = (await pending()).count;
          logger.event(
            LogEvents.syncHermesOutboxBackgroundObserved,
            fields: {'count': LogValue.count(count)},
          );
          if (count > 0 || owner.admitting) {
            if (android) {
              final release = await owner.reserve();
              release();
            } else {
              // iOS cancels BGProcessingTasks after a user force-quit; its current
              // push bridge only journals hints and cannot execute outbound work.
              waiting('ios_force_quit_execution_unavailable', count);
            }
          }
        } on Object catch (error) {
          logger.event(
            error is TimeoutException
                ? LogEvents.syncHermesBackgroundSendTimedOut
                : LogEvents.syncHermesBackgroundSendFailed,
            fields: {
              'phase': LogValue.token('background'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.hermesBackgroundSendFailed,
              ),
            },
          );
        }
      }());
    },
  );
  ref.onDispose(lifecycle.dispose);
  return owner;
});
