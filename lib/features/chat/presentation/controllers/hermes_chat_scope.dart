// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../../hermes/hermes_interactive_messenger_provider.dart';
import '../../../hermes/hermes_rich_message.dart';
import '../../../hermes/hermes_transient_status.dart';
import '../../../hermes/hermes_transient_status_provider.dart';

/// One coherent set of account-owned Hermes presentation dependencies.
@immutable
final class HermesChatScope {
  const HermesChatScope({
    required this.identity,
    required this.messengerRepository,
    required this.richRepository,
    required this.transientStatusStore,
    required this.statusLeaseCoordinator,
    required this.interactiveMessengerActions,
  });

  final LocalDataIdentity identity;
  final HermesMessengerRepository messengerRepository;
  final HermesRichMessengerRepository richRepository;
  final HermesTransientStatusStore transientStatusStore;
  final HermesTransientStatusLeaseCoordinator statusLeaseCoordinator;
  final HermesInteractiveMessengerActions interactiveMessengerActions;
}

final hermesTransientStatusLeaseCoordinatorProvider =
    Provider<HermesTransientStatusLeaseCoordinator>((ref) {
      ref.watch(localDataIdentityProvider);
      return HermesTransientStatusLeaseCoordinator();
    });

/// Reads every account-owned Hermes dependency in one provider evaluation.
final hermesChatScopeProvider = Provider<HermesChatScope>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final messengerRepository = ref.watch(hermesMessengerRepositoryProvider);
  final richRepository = ref.watch(hermesRichMessengerRepositoryProvider);
  final transientStatusStore = ref.watch(hermesTransientStatusStoreProvider);
  final statusLeaseCoordinator = ref.watch(
    hermesTransientStatusLeaseCoordinatorProvider,
  );
  final interactiveMessengerActions = ref.watch(
    hermesInteractiveMessengerActionsProvider,
  );
  return HermesChatScope(
    identity: identity,
    messengerRepository: messengerRepository,
    richRepository: richRepository,
    transientStatusStore: transientStatusStore,
    statusLeaseCoordinator: statusLeaseCoordinator,
    interactiveMessengerActions: interactiveMessengerActions,
  );
});

final class _HermesStatusRouteKey {
  const _HermesStatusRouteKey({
    required this.identity,
    required this.store,
    required this.conversationId,
  });

  final LocalDataIdentity identity;
  final HermesTransientStatusStore store;
  final int conversationId;

  @override
  bool operator ==(Object other) =>
      other is _HermesStatusRouteKey &&
      identity == other.identity &&
      identical(store, other.store) &&
      conversationId == other.conversationId;

  @override
  int get hashCode =>
      Object.hash(identity, identityHashCode(store), conversationId);
}

final class _HermesStatusChannelKey {
  const _HermesStatusChannelKey({
    required this.store,
    required this.gatewayId,
    required this.channelId,
  });

  final HermesTransientStatusStore store;
  final String gatewayId;
  final String channelId;

  @override
  bool operator ==(Object other) =>
      other is _HermesStatusChannelKey &&
      identical(store, other.store) &&
      gatewayId == other.gatewayId &&
      channelId == other.channelId;

  @override
  int get hashCode =>
      Object.hash(identityHashCode(store), gatewayId, channelId);
}

/// Keeps status cleanup owned by the newest route for one conversation.
///
/// It stores only lease tokens. The status value remains owned by
/// [HermesTransientStatusStore].
final class HermesTransientStatusLeaseCoordinator {
  final Map<_HermesStatusRouteKey, Object> _routeOwners =
      <_HermesStatusRouteKey, Object>{};
  final Map<_HermesStatusChannelKey, Object> _channelOwners =
      <_HermesStatusChannelKey, Object>{};

  Object openRoute(HermesChatScope scope, int conversationId) {
    final key = _routeKey(scope, conversationId);
    final previous = _routeOwners[key];
    if (previous != null) {
      _channelOwners.removeWhere((_, owner) => identical(owner, previous));
    }
    final owner = Object();
    _routeOwners[key] = owner;
    return owner;
  }

  bool isCurrentRoute(
    HermesChatScope scope,
    int conversationId,
    Object owner,
  ) => identical(_routeOwners[_routeKey(scope, conversationId)], owner);

  void claimChannel(
    HermesChatScope scope,
    int conversationId,
    Object owner,
    HermesConversationBinding binding,
  ) {
    if (!isCurrentRoute(scope, conversationId, owner)) return;
    _channelOwners[_channelKey(scope, binding)] = owner;
  }

  void closeRoute({
    required HermesChatScope scope,
    required int conversationId,
    required Object owner,
    HermesConversationBinding? binding,
  }) {
    final routeKey = _routeKey(scope, conversationId);
    if (!identical(_routeOwners[routeKey], owner)) return;
    if (binding != null) {
      final channelKey = _channelKey(scope, binding);
      final channelOwner = _channelOwners[channelKey];
      if (channelOwner == null || identical(channelOwner, owner)) {
        scope.transientStatusStore.accept(
          HermesTransientStatusClear(
            gatewayId: binding.gatewayId,
            channelId: binding.channelId,
          ),
        );
      }
      if (identical(channelOwner, owner)) _channelOwners.remove(channelKey);
    }
    _routeOwners.remove(routeKey);
  }

  _HermesStatusRouteKey _routeKey(HermesChatScope scope, int conversationId) =>
      _HermesStatusRouteKey(
        identity: scope.identity,
        store: scope.transientStatusStore,
        conversationId: conversationId,
      );

  _HermesStatusChannelKey _channelKey(
    HermesChatScope scope,
    HermesConversationBinding binding,
  ) => _HermesStatusChannelKey(
    store: scope.transientStatusStore,
    gatewayId: binding.gatewayId,
    channelId: binding.channelId,
  );

  @visibleForTesting
  int get debugActiveRouteCount => _routeOwners.length;
}

/// One detachable binding and subscription for a Hermes chat route.
final class HermesTransientStatusLease {
  HermesTransientStatusLease({
    required this.scope,
    required this.conversationId,
    required void Function(HermesTransientStatus? status) onStatus,
  }) : _onStatus = onStatus,
       _owner = scope.statusLeaseCoordinator.openRoute(scope, conversationId) {
    final binding = Future<HermesConversationBinding>.sync(
      () => scope.richRepository.loadConversationBinding(conversationId),
    );
    unawaited(binding.then<void>(_bindingLoaded, onError: _bindingFailed));
  }

  final HermesChatScope scope;
  final int conversationId;
  final Object _owner;
  void Function(HermesTransientStatus? status)? _onStatus;
  HermesConversationBinding? _binding;
  StreamSubscription<HermesTransientStatus?>? _subscription;
  bool _bindingSettled = false;
  bool _closed = false;

  void _bindingLoaded(HermesConversationBinding binding) {
    _bindingSettled = true;
    if (binding.conversationId != conversationId) {
      _reportBlocked('binding_mismatch');
      _publish(null);
      if (_closed) {
        scope.statusLeaseCoordinator.closeRoute(
          scope: scope,
          conversationId: conversationId,
          owner: _owner,
        );
      }
      return;
    }
    if (_closed) {
      scope.statusLeaseCoordinator.closeRoute(
        scope: scope,
        conversationId: conversationId,
        owner: _owner,
        binding: binding,
      );
      return;
    }
    if (!scope.statusLeaseCoordinator.isCurrentRoute(
      scope,
      conversationId,
      _owner,
    )) {
      _reportBlocked('route_superseded');
      _onStatus = null;
      return;
    }
    _binding = binding;
    scope.statusLeaseCoordinator.claimChannel(
      scope,
      conversationId,
      _owner,
      binding,
    );
    _subscription = scope.transientStatusStore
        .watch(gatewayId: binding.gatewayId, channelId: binding.channelId)
        .listen(
          (status) {
            if (!_ownsBinding(binding) ||
                (status != null &&
                    (status.gatewayId != binding.gatewayId ||
                        status.channelId != binding.channelId))) {
              return;
            }
            _publish(status);
          },
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.uiAsyncDependencyDegraded,
              fields: {
                'entityKind': LogValue.token('hermes_chat_scope'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: error,
            );

            if (_ownsBinding(binding)) _publish(null);
          },
          onDone: () {
            if (_ownsBinding(binding)) _publish(null);
          },
        );
  }

  void _bindingFailed(Object error, StackTrace stackTrace) {
    _reportBlocked('binding_failed', error: error);
    _bindingSettled = true;
    _publish(null);
    if (_closed) {
      scope.statusLeaseCoordinator.closeRoute(
        scope: scope,
        conversationId: conversationId,
        owner: _owner,
      );
    }
  }

  void _reportBlocked(String operation, {Object? error}) {
    AppLogger.instance.event(
      LogEvents.uiHermesTransientNoticeBlocked,
      fields: {'operation': LogValue.token(operation)},
      // The logger reserves errorType and encodes it via LogValue.errorType.
      error: error,
    );
  }

  bool _ownsBinding(HermesConversationBinding binding) =>
      !_closed &&
      identical(_binding, binding) &&
      scope.statusLeaseCoordinator.isCurrentRoute(
        scope,
        conversationId,
        _owner,
      );

  void _publish(HermesTransientStatus? status) {
    if (!_closed &&
        scope.statusLeaseCoordinator.isCurrentRoute(
          scope,
          conversationId,
          _owner,
        )) {
      _onStatus?.call(status);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _onStatus = null;
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) unawaited(subscription.cancel());
    final binding = _binding;
    _binding = null;
    if (binding != null || _bindingSettled) {
      scope.statusLeaseCoordinator.closeRoute(
        scope: scope,
        conversationId: conversationId,
        owner: _owner,
        binding: binding,
      );
    }
  }

  @visibleForTesting
  bool get debugHasAttachedCallback => _onStatus != null;
}
