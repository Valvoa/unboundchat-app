// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../data/providers/conversation_unread_reader_provider.dart';
import '../../data/providers/chat_service_providers.dart';

/// Local chats with an assistant message the reader has not seen.
///
/// One shared projection for the chat list, the project chat tab and the
/// desktop sidebar, so every row reads the same answer from one query.
final unseenLocalConversationIdsProvider = StreamProvider.autoDispose<Set<int>>(
  (ref) {
    final reader = ref.watch(conversationUnreadReaderProvider);
    return reader.watchUnseenLocalConversationIds();
  },
);

/// Hermes channels with an unseen answer or an authenticated input request.
final unseenHermesConversationIdsProvider =
    StreamProvider.autoDispose<Set<int>>(
      (ref) => ref
          .watch(conversationUnreadReaderProvider)
          .watchUnseenHermesConversationIds(),
    );

/// Whether a conversation row shows the unread dot and announces it.
///
/// Until the projection loads, a local row reads as read: a dot that appears
/// a moment late is better than one that flashes on a read chat.
bool watchConversationHasUnread(WidgetRef ref, Conversation conversation) {
  final id = conversation.id;
  final projection = conversation.kind == ConversationKind.hermesRelay
      ? unseenHermesConversationIdsProvider
      : unseenLocalConversationIdsProvider;
  final unseen = ref.watch(
    projection.select((unseen) => unseen.value?.contains(id) ?? false),
  );
  // The transcript marks read after painting. Suppress the dot during that
  // write too, so a reply settling in the open chat cannot flash as unread.
  if (!unseen) return false;
  ref.watch(_unreadVisibilityTickProvider);
  return !ref.watch(appLifecycleServiceProvider).isConversationOpen(id);
}

// The lifecycle service stores visibility but does not notify Riverpod. A row
// painted unread while the app slept must rebuild before the first resumed
// frame, rather than wait for the asynchronous read mark.
final _unreadVisibilityTickProvider =
    NotifierProvider.autoDispose<_UnreadVisibilityTick, int>(
      _UnreadVisibilityTick.new,
    );

class _UnreadVisibilityTick extends Notifier<int> with WidgetsBindingObserver {
  @override
  int build() {
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() => WidgetsBinding.instance.removeObserver(this));
    return 0;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    this.state++;
  }
}
