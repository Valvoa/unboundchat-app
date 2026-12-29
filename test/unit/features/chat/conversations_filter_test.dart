// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter.dart';

/// Build a `Conversation` row purely in memory — no database needed. Defaults
/// keep the row plain (not bookmarked, no folder, plain sync state) so each
/// test only has to override what it actually cares about.
Conversation _conv({
  int id = 1,
  String title = 'Chat',
  DateTime? updatedAt,
  bool isBookmarked = false,
  int? folderId,
  int? projectId,
  ConversationKind kind = ConversationKind.local,
}) {
  final now = updatedAt ?? DateTime(2025, 1, 1);
  return Conversation(
    id: id,
    title: title,
    kind: kind,
    createdAt: now,
    updatedAt: now,
    isBookmarked: isBookmarked,
    folderId: folderId,
    projectId: projectId,
    isAgentic: false,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

void main() {
  group('ConversationsFilter.AllChats', () {
    test('empty input returns empty list', () {
      expect(const AllChats().apply([]), isEmpty);
    });

    test('keeps the repository order, not updatedAt', () {
      // The repository orders by last message. A rename moves only
      // `updatedAt`, which must not lift the renamed chat (phone check 4.2).
      final recentlyActive = _conv(id: 1, updatedAt: DateTime(2025, 1, 1));
      final renamed = _conv(id: 2, updatedAt: DateTime(2025, 6, 1));
      final result = const AllChats().apply([recentlyActive, renamed]);
      expect(result.map((c) => c.id), [1, 2]);
    });

    test('does not lift bookmarks above newer chats', () {
      // "All chats" stays strictly by activity; Favorites is where bookmarks
      // live.
      final newerPlain = _conv(id: 2, updatedAt: DateTime(2025, 6, 1));
      final olderBookmark = _conv(
        id: 1,
        isBookmarked: true,
        updatedAt: DateTime(2025, 1, 1),
      );
      final result = const AllChats().apply([newerPlain, olderBookmark]);
      expect(
        result.first.id,
        2,
        reason: 'newer plain must appear above older bookmark',
      );
    });

    test('does not mutate the input list', () {
      final a = _conv(id: 1, updatedAt: DateTime(2025, 1, 1));
      final b = _conv(id: 2, updatedAt: DateTime(2025, 6, 1));
      final input = [a, b];
      const AllChats().apply(input);
      expect(input, same(input)); // identity preserved
      expect(input.map((c) => c.id), [1, 2]);
    });
  });

  group('ConversationsFilter.Favorites', () {
    test('keeps only bookmarked conversations', () {
      final plain = _conv(id: 1);
      final fav = _conv(id: 2, isBookmarked: true);
      final result = const Favorites().apply([plain, fav]);
      expect(result.map((c) => c.id), [2]);
    });

    test('returns empty when no conversations are bookmarked', () {
      expect(const Favorites().apply([_conv(id: 1), _conv(id: 2)]), isEmpty);
    });

    test('keeps the repository order among bookmarked entries', () {
      final active = _conv(
        id: 1,
        isBookmarked: true,
        updatedAt: DateTime(2025, 1, 1),
      );
      final plain = _conv(id: 3);
      final renamed = _conv(
        id: 2,
        isBookmarked: true,
        updatedAt: DateTime(2025, 6, 1),
      );
      final result = const Favorites().apply([active, plain, renamed]);
      expect(result.map((c) => c.id), [1, 2]);
    });

    test('keeps a bookmarked Hermes chat', () {
      // A Hermes bookmark is a device-local preference, not poisoned cloud
      // state, so Favorites must surface it like any other chat.
      final hermes = _conv(
        id: 1,
        kind: ConversationKind.hermesRelay,
        isBookmarked: true,
      );
      final local = _conv(id: 2, isBookmarked: true);

      expect(
        const Favorites().apply([hermes, local]).map((c) => c.id),
        containsAll(<int>[1, 2]),
      );
    });
  });

  group('ConversationsFilter.FolderFilter', () {
    test('keeps only matching folderId', () {
      final inFolder = _conv(id: 1, folderId: 7);
      final otherFolder = _conv(id: 2, folderId: 8);
      final result = const FolderFilter(7).apply([inFolder, otherFolder]);
      expect(result.map((c) => c.id), [1]);
    });

    test('excludes rows with null folderId', () {
      final inFolder = _conv(id: 1, folderId: 7);
      final unfiled = _conv(id: 2);
      final result = const FolderFilter(7).apply([inFolder, unfiled]);
      expect(result.map((c) => c.id), [1]);
    });

    test('returns empty when no rows match', () {
      final result = const FolderFilter(99).apply([
        _conv(id: 1, folderId: 1),
        _conv(id: 2, folderId: 2),
        _conv(id: 3, folderId: 3),
      ]);
      expect(result, isEmpty);
    });

    test('keeps a foldered Hermes chat', () {
      final hermes = _conv(
        id: 1,
        kind: ConversationKind.hermesRelay,
        folderId: 7,
      );
      final local = _conv(id: 2, folderId: 7);

      expect(
        const FolderFilter(7).apply([hermes, local]).map((c) => c.id),
        containsAll(<int>[1, 2]),
      );
    });

    test('equality + hashCode enable setState identity checks', () {
      // The list screen compares the active filter via `is FolderFilter &&
      // .folderId == folder.id` — equality on the value matters for
      // identity checks when the filter is reassigned each frame.
      expect(const FolderFilter(7) == const FolderFilter(7), isTrue);
      expect(const FolderFilter(7).hashCode, const FolderFilter(7).hashCode);
      expect(const FolderFilter(7) == const FolderFilter(8), isFalse);
    });
  });

  group('ConversationsFilter.ProjectFilter', () {
    test('keeps local matches and ignores a poisoned Hermes project', () {
      final local = _conv(id: 1, projectId: 9);
      final hermes = _conv(
        id: 2,
        kind: ConversationKind.hermesRelay,
        projectId: 9,
      );

      expect(const ProjectFilter(9).apply([hermes, local]), [local]);
    });

    // Phone check 1.5.158, 1.6: the project's Chats tab pins favorites, the
    // home filter for the same project did not. Input is in repository
    // order (last activity, newest first).
    final newestPlain = _conv(id: 6, projectId: 9);
    final newerFavorite = _conv(id: 5, projectId: 9, isBookmarked: true);
    final otherProject = _conv(id: 4, projectId: 8, isBookmarked: true);
    final olderPlain = _conv(id: 3, projectId: 9);
    final oldestFavorite = _conv(id: 2, projectId: 9, isBookmarked: true);
    final unfiled = _conv(id: 1, isBookmarked: true);
    final byActivity = [
      newestPlain,
      newerFavorite,
      otherProject,
      olderPlain,
      oldestFavorite,
      unfiled,
    ];

    test('pins favorites first, like the project Chats tab', () {
      expect(const ProjectFilter(9).apply(byActivity).map((c) => c.id), [
        5,
        2,
        6,
        3,
      ]);
    });

    test('keeps the activity order within favorites and the rest', () {
      final result = const ProjectFilter(9).apply(byActivity);
      expect(
        result.where((c) => c.isBookmarked).map((c) => c.id),
        [5, 2],
        reason: 'favorites, newest activity first',
      );
      expect(
        result.where((c) => !c.isBookmarked).map((c) => c.id),
        [6, 3],
        reason: 'the rest, newest activity first',
      );
    });

    test('does not mutate the input list', () {
      final input = [...byActivity];
      const ProjectFilter(9).apply(input);
      expect(input.map((c) => c.id), [6, 5, 4, 3, 2, 1]);
    });

    test('All chats keeps the same rows unpinned', () {
      expect(const AllChats().apply(byActivity).map((c) => c.id), [
        6,
        5,
        4,
        3,
        2,
        1,
      ]);
    });
  });
}
