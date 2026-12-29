// SPDX-License-Identifier: MIT
import '../models/connector_models.dart';

abstract class ConnectorRepository {
  Future<ConnectorAccountSummary?> getAccount(
    int accountId, {
    bool includeDisconnected = false,
  });

  Future<ConnectorAccountSummary?> getAccountByUuid(
    String accountUuid, {
    bool includeDisconnected = false,
  });

  Future<List<ConnectorAccountSummary>> listAccounts({
    ConnectorProviderType? provider,
    Set<ConnectorAccountStatus>? statuses,
    bool includeDisconnected = false,
  });

  Stream<List<ConnectorAccountSummary>> watchAccounts({
    ConnectorProviderType? provider,
    Set<ConnectorAccountStatus>? statuses,
    bool includeDisconnected = false,
  });

  Future<ConnectorItemSummary?> getItem({
    required int accountId,
    required String itemUuid,
    bool includeDeleted = false,
  });

  Future<List<ConnectorItemSummary>> listItems({
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    Set<String>? mimeTypes,
    String? parentItemUuid,
    bool includeDeleted = false,
    int limit = 100,
  });

  Future<List<ConnectorItemSummary>> searchItems({
    required String query,
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    Set<String>? mimeTypes,
    String? parentItemUuid,
    bool includeDeleted = false,
    int limit = 100,
  });

  /// Resolves a folder item's own local details so callers can confirm a
  /// container exists before listing its children, without ever handling
  /// raw provider IDs. Returns null when the uuid does not resolve.
  Future<ConnectorItemSummary?> getItemByUuid({
    required String itemUuid,
    int? accountId,
    ConnectorProviderType? provider,
  });

  /// Resolves the folder path of an item by walking the locally cached
  /// parent-pointer chain up to the account root, returning only safe
  /// ancestor display names. Never exposes raw provider IDs. See
  /// [ConnectorItemPath] for how partial/root results are signalled.
  Future<ConnectorItemPath> resolveItemPath({
    required String itemUuid,
    int? accountId,
    ConnectorProviderType? provider,
  });

  Future<List<ConnectorGmailMetadataSummary>> listGmailInboxMetadata({
    int? accountId,
    required ConnectorItemKind kind,
    Set<String>? labelIds,
    bool includeDeleted = false,
    int limit = 100,
  });

  Stream<List<ConnectorItemSummary>> watchItems({
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    bool includeDeleted = false,
    int limit = 100,
  });

  Future<ConnectorSnippet?> getSnippet({
    required int accountId,
    required String itemUuid,
  });

  Future<bool> updateSnippet({
    required int accountId,
    required String itemUuid,
    ConnectorSnippet? snippet,
  });

  Future<List<ConnectorSyncCursorSummary>> listCursors({
    required int accountId,
    ConnectorSyncStatus? status,
  });

  Future<ConnectorSyncCursorSummary?> getCursor({
    required int accountId,
    required ConnectorItemKind kind,
    required String cursorKind,
  });

  Future<ConnectorSyncCursorSummary> upsertCursor({
    required int accountId,
    required ConnectorProviderType provider,
    required ConnectorItemKind kind,
    required String cursorKind,
    String? cursorToken,
    DateTime? cursorUpdatedAt,
    ConnectorSyncStatus status = ConnectorSyncStatus.idle,
    DateTime? lastStartedAt,
    DateTime? lastCompletedAt,
    String? errorType,
  });

  Future<bool> updateCursorStatus({
    required int accountId,
    required ConnectorItemKind kind,
    required String cursorKind,
    required ConnectorSyncStatus status,
    String? errorType,
    DateTime? lastStartedAt,
    DateTime? lastCompletedAt,
  });

  Future<bool> deleteCursor({
    required int accountId,
    required ConnectorItemKind kind,
    required String cursorKind,
  });

  Future<bool> disconnectAccount(int accountId);

  Future<bool> disconnectAccountByUuid(String accountUuid);

  Future<int> cleanupProviderMetadata(ConnectorProviderType provider);
}
