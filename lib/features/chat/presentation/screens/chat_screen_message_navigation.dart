// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

extension _ChatMessageNavigation on _ChatScreenState {
  void _prepareMessageNavigation(
    PaginatedMessagesState page,
    PaginatedMessagesNotifier notifier,
  ) {
    if (page.isLoadingInitial || page.error != null) return;
    if (_scroll.userHasChosenPosition) _openingPositionResolved = true;
    final since = _openingUnreadSince;
    // Prove the boundary before picking: the first loaded unread reply may
    // have an older unread neighbour in the previous page.
    final needsUnreadHistory =
        !_openingPositionResolved &&
        since != null &&
        _unreadPages < 10 &&
        page.hasMoreMessages &&
        page.messages.isNotEmpty &&
        page.messages.first.createdAt.isAfter(since);
    if (!_openingPositionResolved && !needsUnreadHistory) {
      _openingPositionResolved = true;
      final firstUnread = page.messages
          .where(
            (message) =>
                message.role == tables.MessageRole.assistant &&
                !message.isDeleted &&
                message.createdAt.isAfter(since!),
          )
          .firstOrNull;
      if (firstUnread != null) {
        _scroll.requestMessage(firstUnread.id, unread: true);
      }
    }
    final target = _scroll.scrollTargetMessageId;
    final needsTargetHistory =
        _scroll.hasPendingTarget &&
        target != null &&
        page.hasMoreMessages &&
        !page.messages.any((message) => message.id == target);
    if (_targetLoadInProgress || (!needsUnreadHistory && !needsTargetHistory)) {
      return;
    }
    _targetLoadInProgress = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (needsUnreadHistory) {
        // Bound automatic opening to ten 50-message pages. Beyond that, open
        // the oldest loaded unread reply; the reader can still page manually.
        _unreadPages++;
        await notifier.loadMoreMessages();
      } else {
        await notifier.loadUntilMessage(target!);
      }
      if (mounted) _finishTargetLoad();
    });
  }

  void _openImageViewer(Attachment attachment) {
    FullScreenImageViewer.show(
      context,
      attachment.filePath,
      title: attachment.fileName,
    );
  }
}
