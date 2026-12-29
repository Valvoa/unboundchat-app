// SPDX-License-Identifier: MIT
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'protocol.dart';

/// Journal cancellation before publishing it. A lost response may be admitted
/// by a replacement gateway, which must not interpret it as a fresh proposal.
Future<void> rememberMembershipCancellation(
  SecureProtocolStore store,
  String requestId,
  Map<String, dynamic> request,
) async {
  try {
    await store.transaction((state) async {
      final pending = protocolMap(
        state['membershipCancellations'] ?? <String, dynamic>{},
      );
      final epoch = state['list']['body']['epoch'] as int;
      pending.removeWhere((_, row) => row['epoch'] < epoch);
      if (pending.length >= 128 && !pending.containsKey(requestId)) {
        protocolFail('limit_exceeded');
      }
      final change = state['deviceChange'];
      pending[requestId] = {
        ...request,
        'epoch': epoch,
        if (change?['actionId'] == request['clientActionId']) ...{
          'previous': change['previous'],
          'next_epoch': (change['epoch'] as int) + 1,
        },
      };
      state['membershipCancellations'] = pending;
    });
  } on Object catch (error) {
    _cancellationDegraded(store, error);
    rethrow;
  }
}

/// Called only after authenticated connector-envelope admission. An accepted
/// cancel RPC is terminal evidence for that exact plan, not for a newer stage.
Future<bool> acceptMembershipCancellation(
  ProtocolClient protocol,
  Map<String, dynamic> payload,
) async {
  if (payload['operation'] != 'membership_plan') return false;
  try {
    return await protocol.store.transaction((state) async {
      final body = protocolMap(payload['body']);
      final request = state['membershipCancellations']?[payload['request_id']];
      final cancelled = protocolMap(
        state['cancelledMembershipPlans'] ?? <String, dynamic>{},
      );
      final old = cancelled[body['plan_id']];
      if (request == null && old == null) return false;
      if (request != null &&
              (body['clientActionId'] != request['clientActionId'] ||
                  request['previous'] != null &&
                      body['previous'] != request['previous'] ||
                  request['next_epoch'] != null &&
                      body['next_epoch'] != request['next_epoch'] ||
                  body['plan_id'] != request['plan_id'] &&
                      request['plan_id'] != request['clientActionId']) ||
          old != null &&
              (body['clientActionId'] != old['clientActionId'] ||
                  body['previous'] != old['previous'] ||
                  body['next_epoch'] != old['next_epoch']) ||
          body['candidate_hash'] != null) {
        protocolFail('revision_conflict');
      }
      final epoch = state['list']['body']['epoch'] as int;
      cancelled.removeWhere((_, row) => row['next_epoch'] <= epoch);
      if (cancelled.length >= 128 && !cancelled.containsKey(body['plan_id'])) {
        protocolFail('limit_exceeded');
      }
      cancelled[body['plan_id'] as String] = {
        'clientActionId': body['clientActionId'],
        'previous': body['previous'],
        'next_epoch': body['next_epoch'],
      };
      // State -> authority is the same lock order used by list activation.
      await protocol.keys?.cancelRotation(
        body['plan_id'] as String,
        onlyIfMatching: true,
      );
      if (state['normalProposal'] == body['plan_id']) {
        state.remove('normalProposal');
      }
      final change = state['deviceChange'];
      if (change?['actionId'] == body['clientActionId'] &&
          !(change['pairId'] == null &&
              canonicalString(change['remove']) !=
                  canonicalString(change['plannedRemove']))) {
        state.remove('deviceChange');
      }
      state['membershipCancellations']?.remove(payload['request_id']);
      state['cancelledMembershipPlans'] = cancelled;
      trustedAddEvent('membership_cancelled', binding: protocol.store.binding);
      return true;
    });
  } on Object catch (error) {
    _cancellationDegraded(protocol.store, error);
    rethrow;
  }
}

void _cancellationDegraded(SecureProtocolStore store, Object error) {
  final full = error is FormatException && error.message == 'limit_exceeded';
  AppLogger.instance.event(
    LogEvents.apiHermesConnectDegraded,
    fields: {
      'stage': LogValue.token('membership_cancel'),
      'state': LogValue.token('membership_cancel_unknown'),
      'gateway': LogValue.ref(LogRef.gateway(store.binding)),
      'reason': LogValue.token(
        full ? 'limit_exceeded' : e2eFailureReason(error),
      ),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(
        full ? AppErrorCode.e2eProtocolStateFull : AppErrorCode.asyncReadFailed,
      ),
    },
  );
}
