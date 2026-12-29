// SPDX-License-Identifier: MIT
final _toolCacheLocator = RegExp(
  r'([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})'
  r'[/\\]tool-cache-'
  r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}\.blob',
);

/// Identifies an automatic tool copy by its chat owner and native locator.
bool isWorkspaceToolCacheHead({
  required String scope,
  required int? conversationId,
  required String fileUuid,
  required String storagePath,
}) {
  if (scope != 'chat' || conversationId == null) return false;
  final match = _toolCacheLocator.matchAsPrefix(storagePath);
  return match != null &&
      match.end == storagePath.length &&
      match[1] == fileUuid;
}
