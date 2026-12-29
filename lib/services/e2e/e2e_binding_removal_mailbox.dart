// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../hermes/hermes_e2e_mailbox.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'protocol/protocol.dart';

/// Hosted deletion keeps the existing protected authority until acknowledgement.
/// The cancelled BYOC journal retries this operation on the next initialization.
final class E2eBindingMailboxDeletion {
  E2eBindingMailboxDeletion({
    required this.store,
    required this.keys,
    required this.connect,
    required this.requireCurrent,
    this.deadline = const Duration(seconds: 10),
    int Function()? now,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  final SecureProtocolStore store;
  final BindingKeys keys;
  final Future<HermesMailboxSession> Function() connect;
  final void Function() requireCurrent;
  final Duration deadline;
  final int Function() now;

  /// False means this device lacks the current owner's private key. It may
  /// remove locally, but must never send a destructive relay operation.
  Future<bool> delete() async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiE2eMailboxDeleteStarted,
      fields: {'binding': LogValue.ref(LogRef.gateway(store.binding))},
    );
    HermesMailboxSession? socket;
    var cancelled = false;
    var completed = false;
    try {
      requireCurrent();
      final state = await store.readSnapshot();
      final list = protocolMap(state['list']);
      final body = protocolMap(list['body']);
      final device = await keys.publicDevice();
      final owner = await keys.ownerPublicKey();
      if (owner == null || owner != body['owner_key']) {
        AppLogger.instance.event(
          LogEvents.apiE2eMailboxDeleteOk,
          fields: {
            'owner': LogValue.flag(false),
            'durationMs': LogValue.elapsed(watch.elapsed),
          },
        );
        return false;
      }
      if (!(body['devices'] as List).any((d) => d['id'] == device['id'])) {
        protocolFail('forbidden');
      }
      final pending = await store.transaction((s) async {
        if (canonicalString(s['list']) != canonicalString(list)) {
          protocolFail('stale_epoch');
        }
        if (s['pendingMailboxDelete'] != null) {
          return protocolMap(s['pendingMailboxDelete']);
        }
        final proof = {
          'binding': store.binding,
          'epoch': body['epoch'],
          'list_hash': hex(await sha256(canonical(list))),
          'time': now(),
          'nonce': hex(randomBytes(16)),
        };
        final record = {
          'frame': {
            'type': 'binding_delete',
            'body': proof,
            'signature': hex(
              (await keys.sign([
                ...domain('binding-delete'),
                ...canonical(proof),
              ], owner: true)).bytes,
            ),
          },
          'acknowledged': false,
          'attempted': false,
        };
        s['pendingMailboxDelete'] = record;
        return record;
      });
      if (pending['acknowledged'] != true) {
        await bounded(
          () async {
            final opened = await connect();
            socket = opened;
            // A timed-out connect still owns its socket until it settles.
            if (cancelled) {
              await _close(opened);
              return;
            }
            requireCurrent();
            final frame = await store.transaction((s) async {
              final record = protocolMap(s['pendingMailboxDelete']);
              final frame = protocolMap(record['frame']);
              if (record['attempted'] == false) {
                // Authentication pins the relay clock. Rebase only an unsent
                // proof; unknown outcomes must retain their exact signed bytes.
                final proof = protocolMap(frame['body']);
                proof['time'] = opened is HermesE2eMailbox
                    ? opened.now()
                    : now();
                frame['signature'] = hex(
                  (await keys.sign([
                    ...domain('binding-delete'),
                    ...canonical(proof),
                  ], owner: true)).bytes,
                );
                record['attempted'] = true;
              }
              return frame;
            });
            if (cancelled) return;
            requireCurrent();
            opened.send(frame);
            final reply = await opened.next();
            if (cancelled) return;
            requireCurrent();
            if (reply['type'] == 'error') {
              // An explicit refusal proves the old proof was not accepted.
              // Unknown outcomes keep the exact proof for receipt recovery.
              if (reply['code'] == 'delete_expired' ||
                  reply['code'] == 'stale_epoch') {
                await store.transaction((s) async {
                  s.remove('pendingMailboxDelete');
                });
              }
              throw E2eMailboxDeleteException(
                reason: switch (reply['code']) {
                  'delete_expired' => 'delete_expired',
                  'stale_epoch' => 'stale_epoch',
                  'unknown_operation' => 'unknown_operation',
                  'downgrade_refused' => 'downgrade_refused',
                  'temporarily_unavailable' => 'temporarily_unavailable',
                  'forbidden' => 'forbidden',
                  'unauthenticated' => 'unauthenticated',
                  'invalid_envelope' => 'invalid_envelope',
                  'delete_replayed' => 'delete_replayed',
                  _ => 'refused',
                },
              );
            }
            exact(reply, ['type']);
            if (reply['type'] != 'binding_delete_ok') {
              throw const E2eMailboxDeleteException();
            }
            await store.transaction((s) async {
              protocolMap(s['pendingMailboxDelete'])['acknowledged'] = true;
            });
          }(),
          within: deadline,
          onTimeout: LogEvents.apiE2eMailboxDeleteTimedOut,
          fields: {
            'errorCode': LogValue.errorCode(
              AppErrorCode.e2eMailboxDeleteFailed,
            ),
          },
        );
      }
      requireCurrent();
      AppLogger.instance.event(
        LogEvents.apiE2eMailboxDeleteOk,
        fields: {
          'owner': LogValue.flag(true),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      completed = true;
      return true;
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiE2eMailboxDeleteTimedOut
            : LogEvents.apiE2eMailboxDeleteFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'reason': LogValue.token(
            error is E2eMailboxDeleteException ? error.reason : 'transport',
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eMailboxDeleteFailed),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      rethrow;
    } finally {
      cancelled = true;
      if (socket != null) await _close(socket!, preserveSuccess: completed);
    }
  }

  Future<void> _close(
    HermesMailboxSession socket, {
    bool preserveSuccess = false,
  }) async {
    try {
      await bounded(
        socket.close(),
        within: const Duration(seconds: 2),
        onTimeout: LogEvents.apiE2eMailboxDeleteTimedOut,
        fields: {
          'stage': LogValue.token('socket_close'),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eMailboxDeleteFailed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiE2eMailboxDeleteTimedOut
            : preserveSuccess
            ? LogEvents.apiE2eBindingRemovalDegraded
            : LogEvents.apiE2eMailboxDeleteFailed,
        fields: {
          'stage': LogValue.token('socket_close'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eMailboxDeleteFailed),
        },
      );
      // The durable relay ACK is authoritative. Cleanup has its own bounded
      // diagnostic and cannot revoke deletion or prevent local key retirement.
      if (!preserveSuccess) rethrow;
    }
  }
}

/// The relay refused or garbled an owner-signed `binding_delete`; [reason] is a
/// content-free token for the exported log.
final class E2eMailboxDeleteException with LoggableError implements Exception {
  const E2eMailboxDeleteException({this.reason = 'invalid_response'});
  final String reason;
  @override
  String get errorCode => AppErrorCode.e2eMailboxDeleteFailed;
}
