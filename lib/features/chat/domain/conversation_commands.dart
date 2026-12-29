// SPDX-License-Identifier: MIT
import 'conversation_read_boundary.dart';
import '../../../core/database/tables.dart';
import '../../hermes/hermes_channel_rename.dart';
import '../../hermes/hermes_messenger.dart';
import 'repositories/conversation_repository.dart';

abstract interface class ConversationCommands {
  Future<void> markRead(
    int conversationId, {
    required ConversationKind kind,
    DateTime? readThrough,
  });

  Future<void> rename(
    int conversationId,
    String title, {
    required ConversationKind kind,
  });

  Future<void> setBookmarked(
    int conversationId, {
    required bool bookmarked,
    required ConversationKind kind,
  });

  Future<void> moveToFolder(
    int conversationId, {
    required int? folderId,
    required ConversationKind kind,
  });

  Future<void> delete(int conversationId, {required ConversationKind kind});
}

/// Optional capability of the local conversation store, found by type so the
/// shared [ConversationRepository] contract stays unchanged.
///
/// Opening a chat must clear its unread state on this device at once. The
/// cloud merge of the read marker waits for any running sync cycle and makes
/// network round trips, so it must not sit on that path.
abstract interface class LocalFirstReadMarker {
  /// Completes once the monotonic read watermark is durable on this device.
  ///
  /// Propagation to other devices continues in the background; a failure is
  /// logged, and the next push of the conversation carries the marker.
  Future<void> markReadLocalFirst(int conversationId, {DateTime? readThrough});
}

/// Repository-owned set semantics keep comparison and assignment in one
/// transaction, like the local-first read capability above.
abstract interface class LocalBookmarkWriter {
  Future<void> setBookmarked(int conversationId, bool bookmarked);
}

/// Dispatches a known conversation kind without constructing the unused side.
///
/// Each repository still checks the stored row. A stale or dishonest kind can
/// therefore only fail closed; it cannot cross the local/Hermes boundary.
final class KindAwareConversationCommands implements ConversationCommands {
  const KindAwareConversationCommands({
    required ConversationRepository Function() localRepository,
    required HermesMessengerRepository Function() hermesRepository,
    required HermesChannelRenamer Function() hermesRenamer,
    Future<bool> Function(int, String)? hermesConversationRename,
    Future<void> Function(int)? hermesConversationDelete,
  }) : _localRepository = localRepository,
       _hermesRepository = hermesRepository,
       _hermesRenamer = hermesRenamer,
       _hermesConversationRename = hermesConversationRename,
       _hermesConversationDelete = hermesConversationDelete;

  final ConversationRepository Function() _localRepository;
  final HermesMessengerRepository Function() _hermesRepository;
  final HermesChannelRenamer Function() _hermesRenamer;
  final Future<bool> Function(int, String)? _hermesConversationRename;
  final Future<void> Function(int)? _hermesConversationDelete;

  @override
  Future<void> markRead(
    int conversationId, {
    required ConversationKind kind,
    DateTime? readThrough,
  }) async {
    switch (kind) {
      case ConversationKind.local:
        final repository = _localRepository();
        if (repository case final LocalFirstReadMarker marker) {
          await marker.markReadLocalFirst(
            conversationId,
            readThrough: readThrough,
          );
          return;
        }
        await repository.markAsRead(conversationId, readThrough: readThrough);
      case ConversationKind.hermesRelay:
        if (readThrough == null) {
          throw ArgumentError.notNull('readThrough');
        }
        await _hermesRepository().markConversationRead(
          conversationId,
          readThrough: readThrough,
        );
    }
  }

  Future<void> markReadExact(
    int conversationId, {
    required ConversationKind kind,
    required ConversationReadBoundary boundary,
    required DateTime legacyReadThrough,
  }) async {
    final Object repository = kind == ConversationKind.local
        ? _localRepository()
        : _hermesRepository();
    if (repository is ExactConversationReadRepository) {
      await repository.markReadExact(
        conversationId,
        boundary,
        legacyReadThrough,
      );
    } else {
      await markRead(
        conversationId,
        kind: kind,
        readThrough: legacyReadThrough,
      );
    }
  }

  @override
  Future<void> rename(
    int conversationId,
    String title, {
    required ConversationKind kind,
  }) async {
    switch (kind) {
      case ConversationKind.local:
        await _localRepository().updateTitle(conversationId, title);
      case ConversationKind.hermesRelay:
        await _renameHermesChannel(conversationId, title);
    }
  }

  /// Uses durable v3 conversation work when the negotiated transport supports
  /// it. A false callback result retains the existing legacy channel port.
  Future<void> _renameHermesChannel(int conversationId, String title) async {
    final rename = _hermesConversationRename;
    if (rename != null && await rename(conversationId, title.trim())) {
      return;
    }
    final displayName = title.trim();
    if (!isValidHermesChannelDisplayName(displayName)) {
      throw const HermesChannelRenameException(
        HermesChannelRenameFailure.invalidName,
      );
    }
    final repository = _hermesRepository();
    final binding = await repository.loadConversationBinding(conversationId);
    await _hermesRenamer().renameChannel(
      gatewayId: binding.gatewayId,
      channelId: binding.channelId,
      displayName: displayName,
    );
    await repository.applyConfirmedChannelRename(
      conversationId: conversationId,
      gatewayId: binding.gatewayId,
      channelId: binding.channelId,
      displayName: displayName,
    );
  }

  @override
  Future<void> setBookmarked(
    int conversationId, {
    required bool bookmarked,
    required ConversationKind kind,
  }) async {
    switch (kind) {
      case ConversationKind.local:
        final repository = _localRepository();
        await (repository as LocalBookmarkWriter).setBookmarked(
          conversationId,
          bookmarked,
        );
      case ConversationKind.hermesRelay:
        await _hermesRepository().setBookmarkedLocally(
          conversationId,
          bookmarked: bookmarked,
        );
    }
  }

  @override
  Future<void> moveToFolder(
    int conversationId, {
    required int? folderId,
    required ConversationKind kind,
  }) async {
    switch (kind) {
      case ConversationKind.local:
        await _localRepository().updateFolder(conversationId, folderId);
      case ConversationKind.hermesRelay:
        await _hermesRepository().setFolderLocally(
          conversationId,
          folderId: folderId,
        );
    }
  }

  @override
  Future<void> delete(
    int conversationId, {
    required ConversationKind kind,
  }) async {
    switch (kind) {
      case ConversationKind.local:
        await _localRepository().deleteConversation(conversationId);
      case ConversationKind.hermesRelay:
        final delete = _hermesConversationDelete;
        // Remote confirmation belongs to the injected lifecycle owner. Missing
        // wiring must never silently erase the only remaining local copy.
        if (delete == null) {
          throw StateError('hermes_delete_unavailable');
        }
        await delete(conversationId);
    }
  }
}
