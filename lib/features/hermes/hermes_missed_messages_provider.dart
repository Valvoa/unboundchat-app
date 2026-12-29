// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/hermes/hermes_missed_messages_display.dart';
import 'hermes_messenger_provider.dart';
import 'hermes_missed_messages.dart';

final hermesMissedMessagesRepositoryProvider =
    Provider<HermesMissedMessagesRepository?>((ref) {
      final repository = ref.watch(hermesMessengerRepositoryProvider);
      if (repository case HermesMissedMessagesRepository missed) return missed;
      return null;
    });

final hermesMissedMessagesProvider = StreamProvider.autoDispose
    .family<List<HermesMissedMessagesNotice>, int>(
      (ref, conversationId) =>
          ref
              .watch(hermesMissedMessagesRepositoryProvider)
              ?.watchMissedMessages(conversationId) ??
          Stream.value(const []),
    );

final hermesMarkMissedMessagesShownProvider =
    Provider<void Function(int, HermesMissedMessagesNotice)>((ref) {
      final repository = ref.watch(hermesMissedMessagesRepositoryProvider);
      return (conversationId, noticeId) {
        if (repository != null) {
          markHermesMissedMessagesShown(repository, conversationId, noticeId);
        }
      };
    });
