// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';

import '../../helpers/fake_workspace_file_store.dart';

/// A project row, optionally migrated from a folder.
Project testProject(int id, String name, {String? icon, int? legacyFolderId}) =>
    Project(
      id: id,
      name: name,
      icon: icon,
      legacyFolderId: legacyFolderId,
      createdAt: DateTime(2026, 9, 1),
      updatedAt: DateTime(2026, 9, 1),
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );

/// A local chat, optionally in a project and a folder.
Conversation testConversation(
  int id,
  String title, {
  int? projectId,
  int? folderId,
}) => Conversation(
  id: id,
  title: title,
  kind: ConversationKind.local,
  createdAt: DateTime(2026, 9, 20),
  updatedAt: DateTime(2026, 9, 20 + id % 7),
  lastReadAt: DateTime(2026, 9, 30),
  isBookmarked: false,
  isAgentic: false,
  projectId: projectId,
  folderId: folderId,
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
);

/// Everything the v2 Projects screens read, without Drift streams.
List<Override> runtimeProjectOverrides({
  required FakeWorkspaceFileStore store,
  List<Project> projects = const [],
  List<Conversation> conversations = const [],
  Map<int, int> chatCounts = const {},
  Map<int, int> fileCounts = const {},
  DateTime? now,
}) => [
  conversationsProvider.overrideWith((ref) => Stream.value(conversations)),
  visibleConversationListViewProvider.overrideWith(
    (ref) => AsyncData([
      for (final c in conversations)
        ConversationListItem(
          localConversationId: c.id,
          kind: c.kind,
          title: c.title,
          engineLabel: '',
          activityAt: c.updatedAt,
          createdAt: c.updatedAt,
          preview: null,
          unread: false,
          archived: false,
          availability: ConversationListAvailability.available,
          origin: null,
          pendingMutation: null,
        ),
    ]),
  ),
  projectsProvider.overrideWith((ref) => Stream.value(projects)),
  lastMessagePreviewProvider.overrideWith((ref, id) => Stream.value(null)),
  projectFileCountProvider.overrideWith((ref, id) => Stream.value(0)),
  ...workspaceOverrides(store),
  projectConversationCountProvider.overrideWith(
    (ref, id) => Stream.value(chatCounts[id] ?? 0),
  ),
  projectFileCountsProvider.overrideWith((ref) => Stream.value(fileCounts)),
  projectByIdProvider.overrideWith(
    (ref, id) =>
        Stream.value(projects.where((project) => project.id == id).firstOrNull),
  ),
  runtimeProjectChatsProvider.overrideWith(
    (ref, id) => Stream.value(
      conversations.where((chat) => chat.projectId == id).toList(),
    ),
  ),
  folderMergeNoticeDismissedProvider.overrideWith(_NotDismissed.new),
  chatNowProvider.overrideWithValue(now ?? DateTime(2026, 9, 28, 12)),
];

class _NotDismissed extends FolderMergeNoticeDismissed {
  @override
  Future<bool> build() async => false;

  @override
  Future<void> dismiss() async => state = const AsyncData(true);
}
