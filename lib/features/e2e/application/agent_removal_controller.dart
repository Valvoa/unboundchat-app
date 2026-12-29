// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/e2e/e2e_binding_removal.dart';
import '../../../services/e2e/e2e_binding_removal_provider.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

export '../../../services/e2e/e2e_binding_removal.dart'
    show AgentRemovalOutcome;

/// The same partition owner serves setup deletion and management removal.
final agentRemovalOperationProvider =
    Provider<Future<AgentRemovalOutcome> Function(String)>((ref) {
      return (binding) =>
          ref.read(e2eBindingRemovalProvider).removeHostedBinding(binding);
    });

/// Busy bindings for the current ready local partition.
final agentRemovalControllerProvider =
    NotifierProvider<AgentRemovalController, Set<String>>(
      AgentRemovalController.new,
    );

/// Retains in-flight operations across route exits; taps join one operation.
class AgentRemovalController extends Notifier<Set<String>> {
  final _pending = <String, Future<AgentRemovalOutcome>>{};
  Object _scope = Object();

  @override
  Set<String> build() {
    ref.watch(localDataIdentityProvider);
    ref.watch(localDataPartitionAccessProvider);
    _scope = Object();
    _pending.clear();
    return const {};
  }

  /// Fences confirmations and feedback across partition cutovers.
  Object get confirmationScope => _scope;

  /// A retained dialog may act only on its original ready partition.
  bool isCurrentScope(Object scope) =>
      ref.mounted &&
      identical(scope, _scope) &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;

  /// Joins a repeated tap without issuing a second destructive operation.
  Future<AgentRemovalOutcome> remove(String binding) {
    final pending = _pending[binding];
    if (pending != null) return pending;
    late final Future<AgentRemovalOutcome> work;
    work = _remove(binding).whenComplete(() {
      if (identical(_pending[binding], work)) _pending.remove(binding);
    });
    return _pending[binding] = work;
  }

  Future<AgentRemovalOutcome> _remove(String binding) async {
    final scope = _scope;
    state = {...state, binding};
    try {
      return await ref.read(agentRemovalOperationProvider)(binding);
    } on Object catch (error) {
      if (ref.mounted &&
          ref
              .read(e2eBindingRemovalProvider)
              .deferredByConnectionLoss(binding, error)) {
        // Removal everywhere is recorded; the next route publication retries.
        AppLogger.instance.event(
          LogEvents.apiE2eBindingRemovalDegraded,
          fields: {
            'binding': LogValue.ref(LogRef.gateway(binding)),
            'stage': LogValue.token('relay_delete'),
            'state': LogValue.token('finishing'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.e2eBindingRemovalFailed,
            ),
          },
        );
        return AgentRemovalOutcome.finishing;
      }
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiAgentRemovalTimedOut
            : LogEvents.apiAgentRemovalFailed,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(binding)),
          'stage': LogValue.token('operation'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.agentRemovalFailed),
        },
      );
      return AgentRemovalOutcome.failed;
    } finally {
      if (ref.mounted && identical(scope, _scope)) {
        state = {...state}..remove(binding);
      }
    }
  }
}
