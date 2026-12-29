// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/controllers/hermes_chat_scope.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';

final class _Repository extends Mock
    implements HermesMessengerRepository, HermesRichMessengerRepository {}

HermesChatScope _scope(
  _Repository repository,
  HermesTransientStatusStore store,
  HermesTransientStatusLeaseCoordinator coordinator,
) => HermesChatScope(
  identity: const LocalDataIdentity.guest(),
  messengerRepository: repository,
  richRepository: repository,
  transientStatusStore: store,
  statusLeaseCoordinator: coordinator,
  interactiveMessengerActions: HermesInteractiveMessengerActions(
    identity: const LocalDataIdentity.guest(),
    repository: repository,
    partition: LocalDataPartitionState.ready(const LocalDataIdentity.guest()),
    partitionAccess: LocalDataPartitionAccess.ready,
    messenger: null,
    ownsAuthority: () => false,
  ),
);

const _binding = HermesConversationBinding(
  conversationId: 7,
  gatewayId: 'gateway',
  channelId: 'route',
);

void main() {
  final blocked = <Map<String, Object?>?>[];
  setUp(() {
    blocked.clear();
    AppLogger.instance.installBreadcrumbSink((
      eventName, {
      category,
      type,
      data,
    }) {
      if (eventName == LogEvents.uiHermesTransientNoticeBlocked.id) {
        blocked.add(data);
      }
    });
  });
  tearDown(AppLogger.instance.clearBreadcrumbSink);

  test('pending route exit clears only its eventual exact channel', () async {
    final repository = _Repository();
    final store = HermesTransientStatusStore();
    final coordinator = HermesTransientStatusLeaseCoordinator();
    final binding = Completer<HermesConversationBinding>();
    when(
      () => repository.loadConversationBinding(7),
    ).thenAnswer((_) => binding.future);
    addTearDown(store.dispose);
    final routeStatuses = <HermesTransientStatus?>[];
    final otherStatuses = <HermesTransientStatus?>[];
    final routeSubscription = store
        .watch(gatewayId: 'gateway', channelId: 'route')
        .listen(routeStatuses.add);
    final otherSubscription = store
        .watch(gatewayId: 'gateway', channelId: 'other')
        .listen(otherStatuses.add);
    addTearDown(routeSubscription.cancel);
    addTearDown(otherSubscription.cancel);
    final expiry = DateTime.now().add(const Duration(minutes: 1));
    store.accept(
      HermesTransientStatusActive(
        gatewayId: 'gateway',
        channelId: 'route',
        kind: HermesTransientStatusKind.working,
        expiresAt: expiry,
      ),
    );
    store.accept(
      HermesTransientStatusActive(
        gatewayId: 'gateway',
        channelId: 'other',
        kind: HermesTransientStatusKind.working,
        expiresAt: expiry,
      ),
    );
    final lease = HermesTransientStatusLease(
      scope: _scope(repository, store, coordinator),
      conversationId: 7,
      onStatus: (_) {},
    );

    lease.close();
    expect(lease.debugHasAttachedCallback, isFalse);
    binding.complete(_binding);
    await Future<void>.delayed(Duration.zero);

    expect(routeStatuses.last, isNull);
    expect(otherStatuses.last, isNotNull);
  });

  test(
    'successor lease protects a reused channel from old late cleanup',
    () async {
      final repository = _Repository();
      final store = HermesTransientStatusStore();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final oldBinding = Completer<HermesConversationBinding>();
      final newBinding = Completer<HermesConversationBinding>();
      var call = 0;
      when(() => repository.loadConversationBinding(7)).thenAnswer((_) {
        call++;
        return call == 1 ? oldBinding.future : newBinding.future;
      });
      addTearDown(store.dispose);
      final scope = _scope(repository, store, coordinator);
      final oldLease = HermesTransientStatusLease(
        scope: scope,
        conversationId: 7,
        onStatus: (_) {},
      );
      final successorStatuses = <HermesTransientStatus?>[];
      final successor = HermesTransientStatusLease(
        scope: scope,
        conversationId: 7,
        onStatus: successorStatuses.add,
      );
      oldLease.close();
      newBinding.complete(_binding);
      await Future<void>.delayed(Duration.zero);
      store.accept(
        HermesTransientStatusActive(
          gatewayId: 'gateway',
          channelId: 'route',
          kind: HermesTransientStatusKind.typing,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(successorStatuses.last, isNotNull);

      oldBinding.complete(_binding);
      await Future<void>.delayed(Duration.zero);

      expect(successorStatuses.last, isNotNull);
      successor.close();
    },
  );

  test('binding error is truthful absence and detaches after close', () async {
    final repository = _Repository();
    final store = HermesTransientStatusStore();
    final coordinator = HermesTransientStatusLeaseCoordinator();
    final binding = Completer<HermesConversationBinding>();
    when(
      () => repository.loadConversationBinding(7),
    ).thenAnswer((_) => binding.future);
    addTearDown(store.dispose);
    final statuses = <HermesTransientStatus?>[];
    final lease = HermesTransientStatusLease(
      scope: _scope(repository, store, coordinator),
      conversationId: 7,
      onStatus: statuses.add,
    );

    binding.completeError(StateError('binding absent'));
    await Future<void>.delayed(Duration.zero);

    expect(statuses, <HermesTransientStatus?>[null]);
    expect(blocked.single?['operation'], 'binding_failed');
    expect(coordinator.debugActiveRouteCount, 1);
    lease.close();
    expect(lease.debugHasAttachedCallback, isFalse);
    expect(coordinator.debugActiveRouteCount, 0);
  });

  test('synchronous binding error is also truthful absence', () async {
    final repository = _Repository();
    final store = HermesTransientStatusStore();
    final coordinator = HermesTransientStatusLeaseCoordinator();
    when(
      () => repository.loadConversationBinding(7),
    ).thenThrow(StateError('binding failed before returning a future'));
    addTearDown(store.dispose);
    final statuses = <HermesTransientStatus?>[];

    final lease = HermesTransientStatusLease(
      scope: _scope(repository, store, coordinator),
      conversationId: 7,
      onStatus: statuses.add,
    );
    await Future<void>.delayed(Duration.zero);

    expect(statuses, <HermesTransientStatus?>[null]);
    expect(blocked.single?['operation'], 'binding_failed');
    lease.close();
    expect(coordinator.debugActiveRouteCount, 0);
  });
  test('mismatched binding logs why status is absent', () async {
    final repository = _Repository();
    final store = HermesTransientStatusStore();
    final coordinator = HermesTransientStatusLeaseCoordinator();
    when(
      () => repository.loadConversationBinding(8),
    ).thenAnswer((_) async => _binding);
    addTearDown(store.dispose);
    final statuses = <HermesTransientStatus?>[];
    final lease = HermesTransientStatusLease(
      scope: _scope(repository, store, coordinator),
      conversationId: 8,
      onStatus: statuses.add,
    );
    addTearDown(lease.close);
    await Future<void>.delayed(Duration.zero);
    expect(statuses, <HermesTransientStatus?>[null]);
    expect(blocked.single?['operation'], 'binding_mismatch');
  });

  test('superseded pending route logs without publishing status', () async {
    final repository = _Repository();
    final store = HermesTransientStatusStore();
    final coordinator = HermesTransientStatusLeaseCoordinator();
    final binding = Completer<HermesConversationBinding>();
    when(
      () => repository.loadConversationBinding(7),
    ).thenAnswer((_) => binding.future);
    addTearDown(store.dispose);
    final scope = _scope(repository, store, coordinator);
    final oldStatuses = <HermesTransientStatus?>[];
    final oldLease = HermesTransientStatusLease(
      scope: scope,
      conversationId: 7,
      onStatus: oldStatuses.add,
    );
    final newLease = HermesTransientStatusLease(
      scope: scope,
      conversationId: 7,
      onStatus: (_) {},
    );
    addTearDown(oldLease.close);
    addTearDown(newLease.close);
    binding.complete(_binding);
    await Future<void>.delayed(Duration.zero);
    expect(oldStatuses, isEmpty);
    expect(blocked.single?['operation'], 'route_superseded');
  });
}
