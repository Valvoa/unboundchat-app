// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show SocketException;

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../hermes/hermes_e2e_gateway_store.dart';
import 'protocol/protocol.dart';
import 'e2e_departure.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Scope confirmed by removal; an unknown relay outcome never frees a slot.
enum AgentRemovalOutcome {
  /// The relay durably acknowledged the owner-signed deletion.
  removedEverywhere,

  /// This device erased its authority without claiming global deletion.
  removedHereOnly,

  /// A committed local departure is still rolling forward.
  finishing,

  /// Storage could not confirm whether a departure intent was committed.
  unconfirmed,

  /// Removal failed before committing; the caller may offer a retry.
  failed,
}

/// Removes paired authority; hosted owners also retire the relay allocation.
/// Saved conversations, transcripts and drafts remain in the local database.
final class E2eBindingRemoval {
  E2eBindingRemoval({
    required this.store,
    required this.stopBinding,
    required this.clearPushTarget,
    required this.publishRemoval,
    required this.requireCurrent,
    this.deleteHostedMailbox,
    this.departure,
    this.requestMembershipLeave,
    this.leaveDeadline = const Duration(milliseconds: 7500),
    this.protocolStoreFor,
    this.pushDeadline = const Duration(seconds: 3),
  });

  final Future<bool> Function(String binding)? deleteHostedMailbox;
  final Future<String> Function(String binding)? requestMembershipLeave;
  final Duration leaveDeadline;
  final E2eDeparture? departure;
  final SecureProtocolStore Function(String binding)? protocolStoreFor;
  final HermesE2eGatewayStore store;
  final Future<void> Function(String) stopBinding;
  final Future<void> Function(String) clearPushTarget;
  final Future<void> Function() publishRemoval;
  final void Function() requireCurrent;
  final Duration pushDeadline;
  final _pending = <String, Future<AgentRemovalOutcome>>{};

  /// The error that ended a binding's latest hosted removal when its pending
  /// intent was committed and only the connection was lost or timed out.
  final _connectionLost = <String, Object>{};

  /// Concurrent calls join the same removal. Unknown bindings are harmless.
  Future<void> removeBinding(String binding) async =>
      await (_pending[binding] ??= _remove(binding, deleteMailbox: false)
          .whenComplete(() {
            _pending.remove(binding);
          }));

  Future<AgentRemovalOutcome> removeHostedBinding(String binding) =>
      _pending[binding] ??= _remove(binding, deleteMailbox: true).whenComplete(
        () {
          _pending.remove(binding);
        },
      );

  /// True when [error] ended this binding's latest hosted removal after its
  /// pending intent was committed, because the connection was lost or the
  /// bounded relay deletion timed out. [resumePending] retries that removal;
  /// every other failure, including explicit relay refusals, returns false.
  bool deferredByConnectionLoss(String binding, Object error) =>
      identical(_connectionLost[binding], error);

  /// A socket-layer failure or a timeout with unknown outcome. The mailbox's
  /// shared closed/unavailable failures may follow a deliberate relay close.
  static bool _isConnectionLoss(Object error) =>
      error is TimeoutException ||
      (error is SocketException &&
          !identical(error, const SocketException('mailbox_closed')) &&
          !identical(error, const SocketException('mailbox_unavailable')));

  /// Exclude every pending binding even if its retry cannot reach the relay.
  /// Called before runtime route admission, independently of connector health.
  Future<Map<String, dynamic>> resumePending(
    Map<String, dynamic> routes, {
    Future<AgentRemovalOutcome> Function(String)? remove,
  }) async {
    final departing = await _resumeDeparture(routes.keys);
    final runnable = Map<String, dynamic>.of(routes);
    await Future.wait(
      routes.keys.map((binding) async {
        if (departing.contains(binding)) {
          runnable.remove(binding);
          AppLogger.instance.event(
            LogEvents.apiAgentRemovalResumed,
            fields: {
              'binding': LogValue.ref(LogRef.gateway(binding)),
              'state': LogValue.token('departing'),
            },
          );
          return;
        }
        try {
          final record = await protocolStoreFor!(binding).readRecord();
          if (record.state != ProtocolRecordState.active) {
            runnable.remove(binding);
            AppLogger.instance.event(
              LogEvents.apiAgentRemovalResumed,
              fields: {
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'state': LogValue.token(record.state.name),
              },
            );
            return;
          }
          final state = record.snapshot!;
          if (state['agentRemovalPending'] != true) return;
          runnable.remove(binding);
          AppLogger.instance.event(
            LogEvents.apiAgentRemovalResumed,
            fields: {
              'binding': LogValue.ref(LogRef.gateway(binding)),
              'state': LogValue.token('resumed'),
            },
          );
          await (remove ?? removeHostedBinding)(binding);
        } on Object catch (error) {
          // A protected read failure must never admit an unknown removal state.
          runnable.remove(binding);
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiAgentRemovalTimedOut
                : LogEvents.apiAgentRemovalFailed,
            fields: {
              'binding': LogValue.ref(LogRef.gateway(binding)),
              'stage': LogValue.token('resume'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.agentRemovalFailed),
            },
          );
        }
      }),
    );
    requireCurrent();
    return runnable;
  }

  /// Bindings whose committed departure could not roll forward. The journal
  /// also holds the local-erase intent, so a failed resume holds those back;
  /// only an unreadable journal admits the others, as in #2211.
  Future<Set<String>> _resumeDeparture(Iterable<String> bindings) async {
    final departure = this.departure;
    if (departure == null) return const {};
    try {
      await departure.resume();
      return const {};
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalFailed,
        fields: {
          'stage': LogValue.token('departure_resume'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
        },
      );
    }
    final departing = <String>{};
    for (final binding in bindings) {
      try {
        if (await departure.hasIntent(binding)) departing.add(binding);
      } on Object catch (error) {
        // The departure's own drain keeps retrying the journal.
        AppLogger.instance.event(
          LogEvents.apiE2eBindingRemovalFailed,
          fields: {
            'stage': LogValue.token('departure_check'),
            'binding': LogValue.ref(LogRef.gateway(binding)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.e2eBindingRemovalFailed,
            ),
          },
        );
      }
    }
    return departing;
  }

  Duration _remainingBudget(Stopwatch watch, Duration ceiling) {
    // Both best-effort network phases reserve local retirement time inside
    // the eight-second window, including time already spent reading routes.
    final remaining = const Duration(milliseconds: 7500) - watch.elapsed;
    if (remaining < Duration.zero) return Duration.zero;
    return remaining < ceiling ? remaining : ceiling;
  }

  Future<AgentRemovalOutcome> _remove(
    String binding, {
    required bool deleteMailbox,
  }) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalStarted,
      fields: {'binding': LogValue.ref(LogRef.gateway(binding))},
    );
    var stage = 'intent';
    var committedDeparture = false;
    var committedPending = false;
    _connectionLost.remove(binding);
    var outcome = AgentRemovalOutcome.removedHereOnly;
    if (deleteMailbox) {
      AppLogger.instance.event(
        LogEvents.apiAgentRemovalStarted,
        fields: {'binding': LogValue.ref(LogRef.gateway(binding))},
      );
    }
    try {
      requireCurrent();
      final routes = await store.gateways();
      if (routes.containsKey(binding)) {
        var departing = false;
        if (departure != null) {
          stage = 'stop';
          await stopBinding(binding);
          stage = 'departure_intent';
          departing = await departure!.prepare(
            binding,
            protocolMap(routes[binding]),
          );
        }
        committedDeparture = departing;
        final leave = requestMembershipLeave;
        if (leave != null) {
          AppLogger.instance.event(
            LogEvents.apiE2eBindingRemovalStarted,
            fields: {
              'stage': LogValue.token('membership_leave'),
              'binding': LogValue.ref(LogRef.gateway(binding)),
            },
          );
          try {
            final result = await bounded(
              leave(binding),
              within: _remainingBudget(watch, leaveDeadline),
              onTimeout: LogEvents.apiE2eBindingRemovalTimedOut,
              fields: {
                'stage': LogValue.token('membership_leave'),
                'binding': LogValue.ref(LogRef.gateway(binding)),
              },
            );
            AppLogger.instance.event(
              LogEvents.apiE2eBindingRemovalOk,
              fields: {
                'stage': LogValue.token('membership_leave'),
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'state': LogValue.token(result),
                'durationMs': LogValue.elapsed(watch.elapsed),
              },
            );
          } on Object catch (error) {
            // Acceptance is best effort. A missing owner/connector must never
            // prevent the user from erasing this device's local authority.
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.apiE2eBindingRemovalTimedOut
                  : LogEvents.apiE2eBindingRemovalDegraded,
              fields: {
                'stage': LogValue.token('membership_leave'),
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'state': LogValue.token('unknown'),
                'durationMs': LogValue.elapsed(watch.elapsed),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.e2eBindingRemovalFailed,
                ),
              },
            );
          }
        }
        if (deleteMailbox && !departing) {
          await protocolStoreFor!(binding).transaction((state) async {
            state['agentRemovalPending'] = true;
          });
          committedPending = true;
        }
        stage = 'stop';
        if (departure == null) await stopBinding(binding);
        stage = 'relay_delete';
        // A failure retains both authority and intent for startup recovery.
        final remoteDeleted = deleteMailbox && !departing
            ? await (deleteHostedMailbox ??
                  (throw StateError('Mailbox deletion owner unavailable')))(
                binding,
              )
            : false;
        outcome = remoteDeleted
            ? AgentRemovalOutcome.removedEverywhere
            : AgentRemovalOutcome.removedHereOnly;
        stage = 'push_clear';
        if (!remoteDeleted) {
          try {
            await bounded(
              clearPushTarget(binding),
              within: _remainingBudget(watch, pushDeadline),
              onTimeout: LogEvents.apiE2eBindingRemovalTimedOut,
              fields: {
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'stage': LogValue.token('push_clear'),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.e2eBindingPushClearFailed,
                ),
              },
            );
          } on Object catch (error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.apiE2eBindingRemovalTimedOut
                  : LogEvents.apiE2eBindingRemovalDegraded,
              fields: {
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'stage': LogValue.token('push_clear'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.e2eBindingPushClearFailed,
                ),
              },
            );
          }
        }
        requireCurrent();
        stage = 'local_erase';
        await store.removeBinding(binding);
        if (departing) await departure!.locallyErased(binding);
      }
      stage = 'publish';
      await publishRemoval();
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalOk,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(binding)),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (deleteMailbox) {
        AppLogger.instance.event(
          LogEvents.apiAgentRemovalOk,
          fields: {
            'binding': LogValue.ref(LogRef.gateway(binding)),
            'scope': LogValue.token(
              outcome == AgentRemovalOutcome.removedEverywhere
                  ? 'everywhere'
                  : 'here_only',
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
      return outcome;
    } on Object catch (error) {
      // prepare can fail after the native write but before durability readback.
      // A readable absent intent is the only safe basis for offering a retry.
      if (!committedDeparture && stage == 'departure_intent') {
        // Three reads, 50 ms apart, tolerate brief secure-storage hiccups
        // without promising durable progress when the journal stays unreadable.
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            committedDeparture = await departure!.hasIntent(binding);
            break;
          } on Object catch (reconciliationError) {
            AppLogger.instance.event(
              LogEvents.apiE2eBindingRemovalDegraded,
              fields: {
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'stage': LogValue.token('departure_reconcile'),
                'state': LogValue.token('unconfirmed'),
                'errorRuntimeType': LogValue.errorType(reconciliationError),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.e2eBindingRemovalFailed,
                ),
                'durationMs': LogValue.elapsed(watch.elapsed),
              },
            );
            if (attempt == 2) {
              // Expiry may proceed independently if storage later recovers;
              // this neither confirms an intent nor retires local authority.
              departure!.kick();
              return AgentRemovalOutcome.unconfirmed;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
      }
      if (committedDeparture) {
        departure!.kick();
        _reportRollForward(binding, error, watch);
        // Retry local, idempotent retirement only. No network phase is repeated.
        // Attempts are joined, never timed out while a storage mutation runs.
        for (var attempt = 0; attempt < 2; attempt++) {
          try {
            requireCurrent();
            await store.removeBinding(binding);
            await departure!.locallyErased(binding);
            await publishRemoval();
            AppLogger.instance.event(
              LogEvents.apiE2eBindingRemovalOk,
              fields: {
                'binding': LogValue.ref(LogRef.gateway(binding)),
                'stage': LogValue.token('departure_roll_forward'),
                'durationMs': LogValue.elapsed(watch.elapsed),
              },
            );
            return AgentRemovalOutcome.removedHereOnly;
            // log-hygiene: ignore _reportRollForward emits the structured degraded event.
          } on Object catch (retryError) {
            _reportRollForward(binding, retryError, watch);
          }
        }
        return AgentRemovalOutcome.finishing;
      }
      if (committedPending &&
          stage == 'relay_delete' &&
          _isConnectionLoss(error)) {
        _connectionLost[binding] = error;
      }
      if (deleteMailbox) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiAgentRemovalTimedOut
              : LogEvents.apiAgentRemovalFailed,
          fields: {
            'binding': LogValue.ref(LogRef.gateway(binding)),
            'stage': LogValue.token(stage),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.agentRemovalFailed),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiE2eBindingRemovalTimedOut
            : LogEvents.apiE2eBindingRemovalFailed,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(binding)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      rethrow;
    }
  }

  void _reportRollForward(String binding, Object error, Stopwatch watch) {
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalDegraded,
      fields: {
        'binding': LogValue.ref(LogRef.gateway(binding)),
        'stage': LogValue.token('departure_roll_forward'),
        'state': LogValue.token('finishing'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
  }
}
