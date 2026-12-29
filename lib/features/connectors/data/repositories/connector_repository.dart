// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../domain/models/connector_models.dart';
import '../../domain/models/connector_secret_models.dart';
import '../../domain/repositories/connector_repository.dart' as domain;
import 'connector_metadata_repository.dart';
import 'connector_secure_account_store.dart';

export '../../domain/repositories/connector_repository.dart';

final connectorRepositoryProvider = Provider<domain.ConnectorRepository>((ref) {
  return ConnectorRepositoryImpl(
    ref.watch(databaseProvider),
    metadata: ref.watch(connectorMetadataRepositoryProvider),
    secureAccountStore: ref.watch(connectorSecureAccountStoreProvider),
  );
});

/// Implements connector account access across metadata and secure secret storage.
class ConnectorRepositoryImpl implements domain.ConnectorRepository {
  ConnectorRepositoryImpl(
    this._db, {
    ConnectorMetadataRepository? metadata,
    required ConnectorSecureAccountStore secureAccountStore,
  }) : _metadata = metadata ?? ConnectorMetadataRepository(_db),
       _secureAccountStore = secureAccountStore;

  final AppDatabase _db;
  final ConnectorMetadataRepository _metadata;
  final ConnectorSecureAccountStore _secureAccountStore;

  @override
  Future<ConnectorAccountSummary?> getAccount(
    int accountId, {
    bool includeDisconnected = false,
  }) async {
    final query = _db.select(_db.connectorAccounts)
      ..where((t) => t.id.equals(accountId));
    if (!includeDisconnected) {
      query.where((t) => t.disconnectedAt.isNull());
    }
    return (await query.getSingleOrNull())?.toSummary();
  }

  @override
  Future<ConnectorAccountSummary?> getAccountByUuid(
    String accountUuid, {
    bool includeDisconnected = false,
  }) async {
    final safeUuid = _requiredIdentifier(accountUuid, 'accountUuid', 64);
    final query = _db.select(_db.connectorAccounts)
      ..where((t) => t.accountUuid.equals(safeUuid));
    if (!includeDisconnected) {
      query.where((t) => t.disconnectedAt.isNull());
    }
    return (await query.getSingleOrNull())?.toSummary();
  }

  @override
  Future<List<ConnectorAccountSummary>> listAccounts({
    ConnectorProviderType? provider,
    Set<ConnectorAccountStatus>? statuses,
    bool includeDisconnected = false,
  }) async {
    final statusValues = _accountStatusValues(statuses);
    if (statuses != null && statusValues.isEmpty) return const [];

    final query = _db.select(_db.connectorAccounts);
    if (provider != null) {
      query.where((t) => t.provider.isIn(provider.storageValues));
    }
    if (statusValues.isNotEmpty) {
      query.where((t) => t.status.isIn(statusValues));
    }
    if (!includeDisconnected) {
      query.where((t) => t.disconnectedAt.isNull());
    }
    query.orderBy([
      (t) => OrderingTerm.asc(t.provider),
      (t) => OrderingTerm.desc(t.updatedAt),
    ]);

    return (await query.get()).map((row) => row.toSummary()).toList();
  }

  @override
  Stream<List<ConnectorAccountSummary>> watchAccounts({
    ConnectorProviderType? provider,
    Set<ConnectorAccountStatus>? statuses,
    bool includeDisconnected = false,
  }) {
    final statusValues = _accountStatusValues(statuses);
    if (statuses != null && statusValues.isEmpty) {
      return Stream.value(const <ConnectorAccountSummary>[]);
    }

    final query = _db.select(_db.connectorAccounts);
    if (provider != null) {
      query.where((t) => t.provider.isIn(provider.storageValues));
    }
    if (statusValues.isNotEmpty) {
      query.where((t) => t.status.isIn(statusValues));
    }
    if (!includeDisconnected) {
      query.where((t) => t.disconnectedAt.isNull());
    }
    query.orderBy([
      (t) => OrderingTerm.asc(t.provider),
      (t) => OrderingTerm.desc(t.updatedAt),
    ]);

    return query.watch().map(
      (rows) => rows.map((row) => row.toSummary()).toList(growable: false),
    );
  }

  @override
  Future<ConnectorItemSummary?> getItem({
    required int accountId,
    required String itemUuid,
    bool includeDeleted = false,
  }) async {
    final row = await _metadata.getItem(
      accountId: accountId,
      itemUuid: itemUuid,
      includeDeleted: includeDeleted,
    );
    return row?.toSummary();
  }

  @override
  Future<ConnectorItemSummary?> getItemByUuid({
    required String itemUuid,
    int? accountId,
    ConnectorProviderType? provider,
  }) async {
    final row = await _itemRowByUuid(
      itemUuid: itemUuid,
      accountId: accountId,
      provider: provider,
    );
    return row?.toSummary();
  }

  @override
  Future<List<ConnectorItemSummary>> listItems({
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    Set<String>? mimeTypes,
    String? parentItemUuid,
    bool includeDeleted = false,
    int limit = 100,
  }) async {
    final parentProviderItemId = await _resolveParentProviderItemId(
      parentItemUuid: parentItemUuid,
      accountId: accountId,
      provider: provider,
    );
    // A parent filter that cannot be resolved to a container must match
    // nothing rather than silently listing the whole account.
    if (parentItemUuid != null && parentProviderItemId == null) {
      return const [];
    }

    final query = _itemsQuery(
      accountId: accountId,
      provider: provider,
      kind: kind,
      mimeTypes: mimeTypes,
      parentProviderItemId: parentProviderItemId,
      includeDeleted: includeDeleted,
    );
    query
      ..orderBy([
        (t) => OrderingTerm.desc(t.lastSeenAt),
        (t) => OrderingTerm.asc(t.title),
      ])
      ..limit(_safeLimit(limit));

    return (await query.get()).map((row) => row.toSummary()).toList();
  }

  @override
  Future<List<ConnectorItemSummary>> searchItems({
    required String query,
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    Set<String>? mimeTypes,
    String? parentItemUuid,
    bool includeDeleted = false,
    int limit = 100,
  }) async {
    final searchTerm = _safeSearchTerm(query);
    if (searchTerm == null) {
      return listItems(
        accountId: accountId,
        provider: provider,
        kind: kind,
        mimeTypes: mimeTypes,
        parentItemUuid: parentItemUuid,
        includeDeleted: includeDeleted,
        limit: limit,
      );
    }

    final parentProviderItemId = await _resolveParentProviderItemId(
      parentItemUuid: parentItemUuid,
      accountId: accountId,
      provider: provider,
    );
    if (parentItemUuid != null && parentProviderItemId == null) {
      return const [];
    }

    final pattern = _likePattern(searchTerm);
    final searchQuery = _itemsQuery(
      accountId: accountId,
      provider: provider,
      kind: kind,
      mimeTypes: mimeTypes,
      parentProviderItemId: parentProviderItemId,
      includeDeleted: includeDeleted,
    );
    searchQuery
      ..where(
        (t) =>
            t.title.like(pattern, escapeChar: r'\') |
            t.snippet.like(pattern, escapeChar: r'\') |
            t.mimeType.like(pattern, escapeChar: r'\') |
            t.metadata.like(pattern, escapeChar: r'\'),
      )
      ..orderBy([
        (t) => OrderingTerm.desc(t.lastSeenAt),
        (t) => OrderingTerm.asc(t.title),
      ])
      ..limit(_safeLimit(limit));

    return (await searchQuery.get()).map((row) => row.toSummary()).toList();
  }

  @override
  Future<List<ConnectorGmailMetadataSummary>> listGmailInboxMetadata({
    int? accountId,
    required ConnectorItemKind kind,
    Set<String>? labelIds,
    bool includeDeleted = false,
    int limit = 100,
  }) async {
    if (kind != ConnectorItemKind.message && kind != ConnectorItemKind.thread) {
      return const [];
    }
    final requestedLabelIds = _gmailLabelFilterValues(labelIds);
    final requiredLabelIds = <String>{'INBOX', ...requestedLabelIds};
    final query = _itemsQuery(
      accountId: accountId,
      provider: ConnectorProviderType.gmail,
      kind: kind,
      includeDeleted: includeDeleted,
    );
    query.orderBy([
      (t) => OrderingTerm.desc(t.providerUpdatedAt),
      (t) => OrderingTerm.desc(t.lastSeenAt),
      (t) => OrderingTerm.asc(t.title),
      (t) => OrderingTerm.asc(t.id),
    ]);

    final summaries = <ConnectorGmailMetadataSummary>[];
    final safeLimit = _safeLimit(limit);
    var offset = 0;
    // Bound each read, rather than truncating the search before filtering.
    // A read transaction keeps offsets stable while other writers sync mail.
    return _db.transaction(() async {
      while (summaries.length < safeLimit) {
        query.limit(500, offset: offset);
        final rows = await query.get();
        final threadUuidByProviderId = await _gmailThreadUuidByProviderId(rows);
        for (final row in rows) {
          final summary = row.toGmailMetadataSummary(
            threadItemUuid: kind == ConnectorItemKind.thread
                ? row.itemUuid
                : threadUuidByProviderId[_gmailThreadKey(
                    row.accountId,
                    row.threadProviderItemId,
                  )],
          );
          if (!_containsAllLabels(summary.labelIds, requiredLabelIds)) continue;
          summaries.add(summary);
          if (summaries.length >= safeLimit) break;
        }
        if (rows.length < 500) break;
        offset += rows.length;
      }
      return List.unmodifiable(summaries);
    });
  }

  @override
  Stream<List<ConnectorItemSummary>> watchItems({
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    bool includeDeleted = false,
    int limit = 100,
  }) {
    final query = _itemsQuery(
      accountId: accountId,
      provider: provider,
      kind: kind,
      includeDeleted: includeDeleted,
    );
    query
      ..orderBy([
        (t) => OrderingTerm.desc(t.lastSeenAt),
        (t) => OrderingTerm.asc(t.title),
      ])
      ..limit(_safeLimit(limit));

    return query.watch().map(
      (rows) => rows.map((row) => row.toSummary()).toList(growable: false),
    );
  }

  @override
  Future<ConnectorSnippet?> getSnippet({
    required int accountId,
    required String itemUuid,
  }) async {
    final item = await _metadata.getItem(
      accountId: accountId,
      itemUuid: itemUuid,
    );
    return ConnectorSnippet.tryCreate(item?.snippet);
  }

  @override
  Future<bool> updateSnippet({
    required int accountId,
    required String itemUuid,
    ConnectorSnippet? snippet,
  }) {
    return _metadata.updateItemSnippet(
      accountId: accountId,
      itemUuid: itemUuid,
      snippet: snippet?.text,
    );
  }

  @override
  Future<List<ConnectorSyncCursorSummary>> listCursors({
    required int accountId,
    ConnectorSyncStatus? status,
  }) async {
    if (status == ConnectorSyncStatus.unknown) return const [];
    final rows = await _metadata.listCursors(
      accountId: accountId,
      status: status?.storageValue,
    );
    return rows.map((row) => row.toSummary()).toList();
  }

  @override
  Future<ConnectorSyncCursorSummary?> getCursor({
    required int accountId,
    required ConnectorItemKind kind,
    required String cursorKind,
  }) async {
    final safeCursorKind = _requiredIdentifier(cursorKind, 'cursorKind', 64);
    final query = _db.select(_db.connectorSyncCursors)
      ..where(
        (t) =>
            t.accountId.equals(accountId) &
            t.itemType.isIn(kind.storageValues) &
            t.cursorKind.equals(safeCursorKind),
      );
    return (await query.getSingleOrNull())?.toSummary();
  }

  @override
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
  }) async {
    if (status == ConnectorSyncStatus.unknown) {
      throw ArgumentError('Invalid connector sync status');
    }
    final safeCursorKind = _requiredIdentifier(cursorKind, 'cursorKind', 64);
    final account = await _requireAccountForSecrets(
      accountId: accountId,
      provider: provider,
    );
    final secretRef = ConnectorSecretRef.cursorToken(
      provider: provider,
      accountUuid: account.accountUuid,
      itemKind: kind,
      cursorKind: safeCursorKind,
    );
    final cursorPointer = await _storeCursorToken(secretRef, cursorToken);
    final cursor = await _metadata.upsertCursor(
      accountId: accountId,
      provider: provider.storageValue,
      itemType: kind.storageValue,
      cursorKind: safeCursorKind,
      cursorToken: cursorPointer,
      cursorUpdatedAt: cursorUpdatedAt,
      status: status.storageValue,
      lastStartedAt: lastStartedAt,
      lastCompletedAt: lastCompletedAt,
      errorType: errorType,
    );
    return cursor.toSummary();
  }

  @override
  Future<bool> updateCursorStatus({
    required int accountId,
    required ConnectorItemKind kind,
    required String cursorKind,
    required ConnectorSyncStatus status,
    String? errorType,
    DateTime? lastStartedAt,
    DateTime? lastCompletedAt,
  }) {
    if (status == ConnectorSyncStatus.unknown) {
      throw ArgumentError('Invalid connector sync status');
    }
    return _metadata.updateCursorStatus(
      accountId: accountId,
      itemType: kind.storageValue,
      cursorKind: cursorKind,
      status: status.storageValue,
      errorType: errorType,
      lastStartedAt: lastStartedAt,
      lastCompletedAt: lastCompletedAt,
    );
  }

  @override
  Future<bool> deleteCursor({
    required int accountId,
    required ConnectorItemKind kind,
    required String cursorKind,
  }) async {
    final account = await _metadata.getAccount(
      accountId,
      includeDisconnected: true,
    );
    if (account != null) {
      final provider = ConnectorProviderType.fromStorageValue(account.provider);
      if (provider != ConnectorProviderType.unknown) {
        final safeCursorKind = _requiredIdentifier(
          cursorKind,
          'cursorKind',
          64,
        );
        await _secureAccountStore.delete(
          ConnectorSecretRef.cursorToken(
            provider: provider,
            accountUuid: account.accountUuid,
            itemKind: kind,
            cursorKind: safeCursorKind,
          ),
        );
      }
    }
    return _metadata.deleteCursor(
      accountId: accountId,
      itemType: kind.storageValue,
      cursorKind: cursorKind,
    );
  }

  @override
  Future<bool> disconnectAccount(int accountId) async {
    final account = await _metadata.getAccount(
      accountId,
      includeDisconnected: true,
    );
    if (account == null) return false;
    final provider = ConnectorProviderType.fromStorageValue(account.provider);
    if (provider == ConnectorProviderType.unknown) {
      throw ArgumentError('Invalid connector provider');
    }
    await _secureAccountStore.deleteAccountSecrets(
      provider: provider,
      accountUuid: account.accountUuid,
    );
    return _metadata.disconnectAccount(accountId);
  }

  @override
  Future<bool> disconnectAccountByUuid(String accountUuid) async {
    final account = await getAccountByUuid(
      accountUuid,
      includeDisconnected: true,
    );
    if (account == null) return false;
    return disconnectAccount(account.id);
  }

  @override
  Future<int> cleanupProviderMetadata(ConnectorProviderType provider) {
    final delete = _db.delete(_db.connectorAccounts)
      ..where((t) => t.provider.isIn(provider.storageValues));
    return delete.go();
  }

  SimpleSelectStatement<$ConnectorItemsTable, ConnectorItem> _itemsQuery({
    int? accountId,
    ConnectorProviderType? provider,
    ConnectorItemKind? kind,
    Set<String>? mimeTypes,
    String? parentProviderItemId,
    required bool includeDeleted,
  }) {
    final query = _db.select(_db.connectorItems);
    if (accountId != null) {
      query.where((t) => t.accountId.equals(accountId));
    }
    if (provider != null) {
      query.where((t) => t.provider.isIn(provider.storageValues));
    }
    if (kind != null) {
      query.where((t) => t.itemType.isIn(kind.storageValues));
    }
    final safeMimeTypes = _mimeTypeValues(mimeTypes);
    if (safeMimeTypes.isNotEmpty) {
      query.where((t) => t.mimeType.isIn(safeMimeTypes));
    }
    if (parentProviderItemId != null) {
      query.where((t) => t.parentProviderItemId.equals(parentProviderItemId));
    }
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query;
  }

  Future<ConnectorItem?> _itemRowByUuid({
    required String itemUuid,
    int? accountId,
    ConnectorProviderType? provider,
    bool includeDeleted = false,
  }) async {
    final safeUuid = _safeItemUuid(itemUuid);
    if (safeUuid == null) return null;
    final query = _db.select(_db.connectorItems)
      ..where((t) => t.itemUuid.equals(safeUuid));
    if (accountId != null) {
      query.where((t) => t.accountId.equals(accountId));
    }
    if (provider != null) {
      query.where((t) => t.provider.isIn(provider.storageValues));
    }
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    query.limit(1);
    return query.getSingleOrNull();
  }

  Future<ConnectorItem?> _itemRowByProviderItemId({
    required String providerItemId,
    int? accountId,
    ConnectorProviderType? provider,
    bool includeDeleted = false,
  }) async {
    if (providerItemId.isEmpty) return null;
    final query = _db.select(_db.connectorItems)
      ..where((t) => t.providerItemId.equals(providerItemId));
    if (accountId != null) {
      query.where((t) => t.accountId.equals(accountId));
    }
    if (provider != null) {
      query.where((t) => t.provider.isIn(provider.storageValues));
    }
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    query.limit(1);
    return query.getSingleOrNull();
  }

  @override
  Future<ConnectorItemPath> resolveItemPath({
    required String itemUuid,
    int? accountId,
    ConnectorProviderType? provider,
  }) async {
    final row = await _itemRowByUuid(
      itemUuid: itemUuid,
      accountId: accountId,
      provider: provider,
    );
    if (row == null) return ConnectorItemPath.unresolved;

    // Walk parent pointers upward, resolving each raw parent provider id to a
    // cached row (whose title is a safe display name). Never let the raw ids
    // escape. Guard against cycles and pathological depth in malformed caches.
    // `complete` stays true only if every parent link resolves up to a
    // parentless node; it does NOT assert the top is the real My Drive root
    // (the root folder is never cached, and parentless can also mean a
    // shared/orphaned item), so no positive root claim is made from it.
    final rowAccountId = row.accountId;
    final rowProvider = ConnectorProviderType.fromStorageValue(row.provider);

    final segments = <String>[];
    final seen = <String>{};
    var complete = true;
    var parentId = row.parentProviderItemId;
    const maxDepth = 32;
    var depth = 0;
    while (parentId != null && parentId.isNotEmpty) {
      if (depth++ >= maxDepth || !seen.add(parentId)) {
        complete = false;
        break;
      }
      final parentRow = await _itemRowByProviderItemId(
        providerItemId: parentId,
        accountId: rowAccountId,
        provider: rowProvider,
      );
      if (parentRow == null) {
        // Ancestor not in the local cache: path is partial, not rooted.
        complete = false;
        break;
      }
      final title = parentRow.title;
      segments.insert(
        0,
        (title == null || title.isEmpty) ? '(unnamed)' : title,
      );
      parentId = parentRow.parentProviderItemId;
    }

    return ConnectorItemPath(segments: segments, complete: complete);
  }

  /// Resolves a folder's local [itemUuid] to its own raw provider item id so
  /// child rows (whose `parentProviderItemId` points at it) can be filtered.
  /// The raw id never leaves this layer. Returns null when [parentItemUuid]
  /// is null, malformed, or does not resolve to an item with a provider id.
  Future<String?> _resolveParentProviderItemId({
    required String? parentItemUuid,
    int? accountId,
    ConnectorProviderType? provider,
  }) async {
    if (parentItemUuid == null) return null;
    final row = await _itemRowByUuid(
      itemUuid: parentItemUuid,
      accountId: accountId,
      provider: provider,
    );
    final providerItemId = row?.providerItemId;
    if (providerItemId == null || providerItemId.isEmpty) return null;
    return providerItemId;
  }

  Future<ConnectorAccount> _requireAccountForSecrets({
    required int accountId,
    required ConnectorProviderType provider,
  }) async {
    if (provider == ConnectorProviderType.unknown) {
      throw ArgumentError('Invalid connector provider');
    }
    final account = await _metadata.getAccount(
      accountId,
      includeDisconnected: true,
    );
    if (account == null) {
      throw ArgumentError('accountId not found');
    }
    final accountProvider = ConnectorProviderType.fromStorageValue(
      account.provider,
    );
    if (accountProvider != provider) {
      throw ArgumentError('provider does not match account');
    }
    return account;
  }

  Future<String?> _storeCursorToken(
    ConnectorSecretRef ref,
    String? cursorToken,
  ) async {
    if (cursorToken == null || cursorToken.trim().isEmpty) {
      await _secureAccountStore.delete(ref);
      return null;
    }
    final trimmed = cursorToken.trim();
    if (ConnectorSecretRef.isConnectorPointer(trimmed)) {
      final parsed = ConnectorSecretRef.fromPointer(trimmed);
      if (parsed.storageKey != ref.storageKey) {
        throw ArgumentError('cursorToken pointer does not match cursor scope');
      }
      return parsed.pointer;
    }
    await _secureAccountStore.save(ref, cursorToken);
    return ref.pointer;
  }

  Future<Map<String, String>> _gmailThreadUuidByProviderId(
    List<ConnectorItem> rows,
  ) async {
    final providerIds = rows
        .map((row) => row.threadProviderItemId)
        .whereType<String>()
        .where((value) => value.isNotEmpty)
        .toSet();
    if (providerIds.isEmpty) return const {};

    final query = _db.select(_db.connectorItems)
      ..where(
        (t) =>
            t.provider.isIn(ConnectorProviderType.gmail.storageValues) &
            t.itemType.isIn(ConnectorItemKind.thread.storageValues) &
            t.providerItemId.isIn(providerIds),
      );
    final threadRows = await query.get();
    return {
      for (final row in threadRows)
        if (row.providerItemId != null)
          _gmailThreadKey(row.accountId, row.providerItemId): row.itemUuid,
    };
  }
}

extension on ConnectorAccount {
  ConnectorAccountSummary toSummary() {
    return ConnectorAccountSummary(
      id: id,
      accountUuid: accountUuid,
      provider: ConnectorProviderType.fromStorageValue(provider),
      status: ConnectorAccountStatus.fromStorageValue(status),
      grantedScopes: decodeConnectorScopes(grantedScopesJson),
      displayEmail: normalizeConnectorDisplayText(displayEmail, maxChars: 254),
      displayName: normalizeConnectorDisplayText(displayName, maxChars: 255),
      lastErrorType: normalizeConnectorDisplayText(lastErrorType, maxChars: 80),
      lastAuthAt: lastAuthAt,
      createdAt: createdAt,
      updatedAt: updatedAt,
      disconnectedAt: disconnectedAt,
    );
  }
}

extension on ConnectorItem {
  ConnectorItemSummary toSummary() {
    final snippet = ConnectorSnippet.tryCreate(this.snippet);
    final metadata = _decodeItemMetadata(this.metadata);
    final snippetProviderUpdatedAt = _metadataDate(
      metadata[ConnectorSnippetMetadataKeys.providerUpdatedAt],
    );
    return ConnectorItemSummary(
      id: id,
      itemUuid: itemUuid,
      accountId: accountId,
      provider: ConnectorProviderType.fromStorageValue(provider),
      kind: ConnectorItemKind.fromStorageValue(itemType),
      title: normalizeConnectorDisplayText(title, maxChars: 512),
      mimeType: normalizeConnectorDisplayText(mimeType, maxChars: 127),
      providerCreatedAt: providerCreatedAt,
      providerUpdatedAt: providerUpdatedAt,
      firstSeenAt: firstSeenAt,
      lastSeenAt: lastSeenAt,
      snippet: snippet,
      snippetSource: snippet == null
          ? null
          : _snippetSource(metadata[ConnectorSnippetMetadataKeys.source]) ??
                ConnectorSnippetSources.unknown,
      snippetRefreshedAt: snippet == null
          ? null
          : _metadataDate(metadata[ConnectorSnippetMetadataKeys.refreshedAt]),
      snippetProviderUpdatedAt: snippet == null
          ? null
          : snippetProviderUpdatedAt,
      snippetStale: _isSnippetStale(
        snippet: snippet,
        providerUpdatedAt: providerUpdatedAt,
        snippetProviderUpdatedAt: snippetProviderUpdatedAt,
      ),
      isDeleted: isDeleted,
      deletedAt: deletedAt,
    );
  }

  ConnectorGmailMetadataSummary toGmailMetadataSummary({
    required String? threadItemUuid,
  }) {
    final itemSummary = toSummary();
    final metadata = _decodeItemMetadata(this.metadata);
    final labelIds = _metadataLabelIds(metadata['labelIds']);
    final labelCount = _metadataInt(metadata['labelCount']) ?? labelIds.length;
    final snippetProviderUpdatedAt = itemSummary.snippetProviderUpdatedAt;
    return ConnectorGmailMetadataSummary(
      accountId: accountId,
      itemUuid: itemUuid,
      kind: ConnectorItemKind.fromStorageValue(itemType),
      threadItemUuid: threadItemUuid,
      subject: itemSummary.title,
      senderDisplaySummary: normalizeConnectorDisplayText(
        _metadataString(metadata['senderDisplaySummary']),
        maxChars: 255,
      ),
      labelIds: labelIds,
      labelCount: labelCount,
      messageCount: _metadataInt(metadata['messageCount']),
      providerCreatedAt: providerCreatedAt,
      providerUpdatedAt: providerUpdatedAt,
      firstSeenAt: firstSeenAt,
      lastSeenAt: lastSeenAt,
      snippet: itemSummary.snippet,
      snippetSource: itemSummary.snippetSource,
      snippetRefreshedAt: itemSummary.snippetRefreshedAt,
      snippetProviderUpdatedAt: snippetProviderUpdatedAt,
      snippetStale: itemSummary.snippetStale,
      isDeleted: isDeleted,
      deletedAt: deletedAt,
    );
  }
}

extension on ConnectorSyncCursor {
  ConnectorSyncCursorSummary toSummary() {
    return ConnectorSyncCursorSummary(
      id: id,
      accountId: accountId,
      provider: ConnectorProviderType.fromStorageValue(provider),
      itemKind: ConnectorItemKind.fromStorageValue(itemType),
      cursorKind: normalizeConnectorDisplayText(cursorKind, maxChars: 64) ?? '',
      status: ConnectorSyncStatus.fromStorageValue(status),
      hasCursorToken: cursorToken != null && cursorToken!.isNotEmpty,
      cursorUpdatedAt: cursorUpdatedAt,
      lastStartedAt: lastStartedAt,
      lastCompletedAt: lastCompletedAt,
      errorType: normalizeConnectorDisplayText(errorType, maxChars: 80),
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }
}

List<String> _accountStatusValues(Set<ConnectorAccountStatus>? statuses) {
  if (statuses == null) return const [];
  return statuses
      .where((status) => status != ConnectorAccountStatus.unknown)
      .map((status) => status.storageValue)
      .toList(growable: false);
}

List<String> _mimeTypeValues(Set<String>? mimeTypes) {
  if (mimeTypes == null || mimeTypes.isEmpty) return const [];
  final values = <String>[];
  for (final mimeType in mimeTypes) {
    final safe = _requiredIdentifier(mimeType, 'mimeType', 127);
    if (!values.contains(safe)) values.add(safe);
  }
  return values;
}

String _requiredIdentifier(String value, String field, int maxChars) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError('$field is required');
  }
  if (trimmed.length > maxChars || _hasControlChars(trimmed)) {
    throw ArgumentError('Invalid $field');
  }
  if (_containsRawUrl(trimmed) || _isBearerLikeSecret(trimmed)) {
    throw ArgumentError('Unsafe $field');
  }
  return trimmed;
}

String? _safeSearchTerm(String value) {
  final normalized = _normalizeText(value);
  if (normalized == null) return null;
  return normalized.length > 128 ? normalized.substring(0, 128) : normalized;
}

final _itemUuidPattern = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');

/// Local item uuids are opaque identifiers; anything outside the allowlisted
/// charset cannot match a stored row, so treat it as unresolvable.
String? _safeItemUuid(String value) {
  final trimmed = value.trim();
  if (!_itemUuidPattern.hasMatch(trimmed)) return null;
  return trimmed;
}

String _likePattern(String value) {
  final escaped = value
      .replaceAll(r'\', r'\\')
      .replaceAll('%', r'\%')
      .replaceAll('_', r'\_');
  return '%$escaped%';
}

String? _normalizeText(String? value) {
  if (value == null) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x09) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    if (code == 0x20) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    buffer.writeCharCode(code);
    pendingSpace = false;
  }
  final normalized = buffer.toString().trim();
  return normalized.isEmpty ? null : normalized;
}

bool _hasControlChars(String value) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return true;
  }
  return false;
}

bool _containsRawUrl(String value) {
  return RegExp(r'https?://\S+', caseSensitive: false).hasMatch(value);
}

bool _isBearerLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (lower.contains('bearer ') ||
      lower.startsWith('ya29.') ||
      lower.contains('access_token') ||
      lower.contains('refresh_token') ||
      lower.contains('oauth_token')) {
    return true;
  }
  return RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  ).hasMatch(value);
}

Map<String, dynamic> _decodeItemMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return const {};
  try {
    final decoded = jsonDecode(encoded);
    return decoded is Map<String, dynamic> ? decoded : const {};
  } on FormatException {
    return const {};
  }
}

String? _snippetSource(Object? value) {
  if (value is! String) return null;
  final normalized = normalizeConnectorDisplayText(value, maxChars: 64);
  if (normalized == null) return null;
  return ConnectorSnippetSources.allowed.contains(normalized)
      ? normalized
      : null;
}

DateTime? _metadataDate(Object? value) {
  if (value is! String) return null;
  return DateTime.tryParse(value)?.toUtc();
}

bool _isSnippetStale({
  required ConnectorSnippet? snippet,
  required DateTime? providerUpdatedAt,
  required DateTime? snippetProviderUpdatedAt,
}) {
  if (snippet == null) return false;
  if (snippetProviderUpdatedAt == null) return true;
  final providerUpdatedUtc = providerUpdatedAt?.toUtc();
  if (providerUpdatedUtc == null) return false;
  return providerUpdatedUtc.isAfter(snippetProviderUpdatedAt);
}

Set<String> _gmailLabelFilterValues(Set<String>? labels) {
  if (labels == null || labels.isEmpty) return const {};
  final values = <String>{};
  for (final label in labels) {
    final safe = _safeGmailLabelId(label);
    if (safe == null) {
      throw ArgumentError('Invalid Gmail label filter');
    }
    values.add(safe);
  }
  return values;
}

List<String> _metadataLabelIds(Object? raw) {
  if (raw is! List) return const [];
  final labels = <String>[];
  final seen = <String>{};
  for (final value in raw) {
    final safe = _safeGmailLabelId(value);
    if (safe == null || !seen.add(safe)) continue;
    labels.add(safe);
    if (labels.length >= 20) break;
  }
  return List.unmodifiable(labels);
}

String? _safeGmailLabelId(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  if (value.isEmpty || value.length > 64) return null;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpper = code >= 0x41 && code <= 0x5A;
    final isLower = code >= 0x61 && code <= 0x7A;
    final isSafePunctuation = code == 0x2D || code == 0x5F;
    if (!isDigit && !isUpper && !isLower && !isSafePunctuation) return null;
  }
  return value;
}

String? _metadataString(Object? value) {
  return value is String ? value : null;
}

int? _metadataInt(Object? value) {
  if (value is int && value >= 0) return value;
  return null;
}

bool _containsAllLabels(List<String> labels, Set<String> requiredLabels) {
  if (requiredLabels.isEmpty) return true;
  final labelSet = labels.toSet();
  return requiredLabels.every(labelSet.contains);
}

String _gmailThreadKey(int accountId, String? providerItemId) {
  return '$accountId:${providerItemId ?? ''}';
}

int _safeLimit(int limit) {
  if (limit < 1) return 1;
  if (limit > 500) return 500;
  return limit;
}
