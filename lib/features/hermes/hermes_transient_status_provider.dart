// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import 'hermes_messenger_provider.dart';
import 'hermes_transient_status.dart';

/// One RAM-only status store for the current local account partition.
final hermesTransientStatusStoreProvider = Provider<HermesTransientStatusStore>(
  (ref) {
    ref.watch(localDataIdentityProvider);
    final store = HermesTransientStatusStore();
    ref.onDispose(() => unawaited(store.dispose()));
    return store;
  },
);

/// Status for the relay channel bound to one local Hermes conversation.
final hermesConversationTransientStatusProvider = StreamProvider.autoDispose
    .family<HermesTransientStatus?, int>((ref, conversationId) async* {
      final binding = await ref
          .watch(hermesRichMessengerRepositoryProvider)
          .loadConversationBinding(conversationId);
      if (!ref.mounted) return;
      yield* ref
          .watch(hermesTransientStatusStoreProvider)
          .watch(gatewayId: binding.gatewayId, channelId: binding.channelId);
    });
