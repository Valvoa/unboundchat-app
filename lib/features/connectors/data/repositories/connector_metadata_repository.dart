// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';

final connectorMetadataRepositoryProvider =
    Provider<ConnectorMetadataRepository>((ref) {
      return ConnectorMetadataRepository(ref.watch(databaseProvider));
    });

/// Defines the persisted status values accepted for connector accounts.
class ConnectorAccountStatuses {
  ConnectorAccountStatuses._();

  static const connected = 'connected';
  static const authRequired = 'auth_required';
  static const authExpired = 'auth_expired';
  static const error = 'error';
  static const disconnecting = 'disconnecting';

  static const allowed = {
    connected,
    authRequired,
    authExpired,
    error,
    disconnecting,
  };
}

/// Defines the persisted status values accepted for connector sync cursors.
class ConnectorCursorStatuses {
  ConnectorCursorStatuses._();

  static const idle = 'idle';
  static const syncing = 'syncing';
  static const error = 'error';
  static const disabled = 'disabled';

  static const allowed = {idle, syncing, error, disabled};
}

/// Stores bounded connector account, item, and sync-cursor metadata.
class ConnectorMetadataRepository {
  ConnectorMetadataRepository(this._db);

  static const maxAccountMetadataBytes = 4096;
  static const maxItemMetadataBytes = 8192;
  static const maxCursorMetadataBytes = 4096;
  static const maxSnippetChars = 500;
  static const maxSnippetBytes = 2048;

  final AppDatabase _db;
  final _uuid = const Uuid();

  /// Publishes an account grant across its product rows in one transaction.
  Future<T> publishAccountsAtomically<T>(Future<T> Function() publish) =>
      _db.transaction(publish);

  /// Removes scopes explicitly refused for an exact Calendar account.
  ///
  /// Native consent copies grants across Google product rows. Remove the
  /// refused scopes from those copies too so an unrelated consent cannot
  /// carry them forward without proof. Preserve each row's other grants.
  Future<void> removeRefusedGoogleCalendarScopes({
    required String accountUuid,
    required String providerAccountIdHash,
    required List<String> missingScopes,
  }) => _db.transaction(() async {
    final account = await getAccountByUuid(accountUuid);
    if (account == null ||
        account.provider != GoogleConnectorProduct.calendar.storageValue ||
        account.providerAccountIdHash != providerAccountIdHash ||
        account.disconnectedAt != null) {
      return;
    }
    final rows =
        await (_db.select(_db.connectorAccounts)..where(
              (row) =>
                  row.providerAccountIdHash.equals(providerAccountIdHash) &
                  row.disconnectedAt.isNull() &
                  row.provider.isIn(
                    GoogleConnectorProduct.values.map((p) => p.storageValue),
                  ),
            ))
            .get();
    for (final row in rows) {
      final stored = decodeConnectorScopes(row.grantedScopesJson);
      final remaining = stored
          .where((scope) => !missingScopes.contains(scope))
          .toList();
      if (remaining.length == stored.length) continue;
      await (_db.update(
        _db.connectorAccounts,
      )..where((t) => t.id.equals(row.id))).write(
        ConnectorAccountsCompanion(
          grantedScopesJson: Value(_scopesJson(remaining)),
        ),
      );
    }
  });

  Future<ConnectorAccount> upsertAccount({
    String? accountUuid,
    required String provider,
    required String providerAccountIdHash,
    String? displayEmail,
    String? displayName,
    String status = ConnectorAccountStatuses.connected,
    List<String> grantedScopes = const [],
    Map<String, dynamic>? metadata,
    String? lastErrorType,
    DateTime? lastAuthAt,
    DateTime? disconnectedAt,
  }) {
    final safeUuid = accountUuid == null
        ? _uuid.v4()
        : _requiredIdentifier(accountUuid, 'accountUuid', 64);
    final safeProvider = _requiredIdentifier(provider, 'provider', 64);
    final safeHash = _requiredHash(
      providerAccountIdHash,
      'providerAccountIdHash',
    );
    final safeEmail = _optionalText(displayEmail, 'displayEmail', 254);
    final safeName = _optionalText(displayName, 'displayName', 255);
    final safeStatus = _accountStatus(status);
    final safeScopesJson = _scopesJson(grantedScopes);
    final safeMetadata = _metadataJson(
      metadata,
      maxAccountMetadataBytes,
      'metadata',
    );
    final safeLastError = _optionalIdentifier(
      lastErrorType,
      'lastErrorType',
      80,
    );

    return _db.transaction(() async {
      final existing =
          await (_db.select(_db.connectorAccounts)
                ..where(
                  (t) =>
                      t.accountUuid.equals(safeUuid) |
                      (t.provider.equals(safeProvider) &
                          t.providerAccountIdHash.equals(safeHash)),
                )
                ..limit(1))
              .getSingleOrNull();
      final now = DateTime.now();
      if (existing != null) {
        await (_db.update(
          _db.connectorAccounts,
        )..where((t) => t.id.equals(existing.id))).write(
          ConnectorAccountsCompanion(
            provider: Value(safeProvider),
            providerAccountIdHash: Value(safeHash),
            displayEmail: Value(safeEmail),
            displayName: Value(safeName),
            status: Value(safeStatus),
            grantedScopesJson: Value(safeScopesJson),
            metadata: Value(safeMetadata),
            lastErrorType: Value(safeLastError),
            lastAuthAt: Value(lastAuthAt),
            updatedAt: Value(now),
            disconnectedAt: Value(disconnectedAt),
          ),
        );
        final account = await getAccount(
          existing.id,
          includeDisconnected: true,
        );
        return account!;
      }

      final id = await _db
          .into(_db.connectorAccounts)
          .insert(
            ConnectorAccountsCompanion.insert(
              accountUuid: safeUuid,
              provider: safeProvider,
              providerAccountIdHash: safeHash,
              displayEmail: Value(safeEmail),
              displayName: Value(safeName),
              status: Value(safeStatus),
              grantedScopesJson: Value(safeScopesJson),
              metadata: Value(safeMetadata),
              lastErrorType: Value(safeLastError),
              lastAuthAt: Value(lastAuthAt),
              createdAt: Value(now),
              updatedAt: Value(now),
              disconnectedAt: Value(disconnectedAt),
            ),
          );
      final account = await getAccount(id, includeDisconnected: true);
      return account!;
    });
  }

  Future<ConnectorAccount?> getAccount(
    int id, {
    bool includeDisconnected = true,
  }) {
    final query = _db.select(_db.connectorAccounts)
      ..where((t) => t.id.equals(id));
    if (!includeDisconnected) {
      query.where((t) => t.disconnectedAt.isNull());
    }
    return query.getSingleOrNull();
  }

  Future<ConnectorAccount?> getAccountByUuid(String accountUuid) {
    final safeUuid = _requiredIdentifier(accountUuid, 'accountUuid', 64);
    return (_db.select(
      _db.connectorAccounts,
    )..where((t) => t.accountUuid.equals(safeUuid))).getSingleOrNull();
  }

  Future<ConnectorAccount?> getAccountByProviderHash({
    required String provider,
    required String providerAccountIdHash,
  }) {
    final safeProvider = _requiredIdentifier(provider, 'provider', 64);
    final safeHash = _requiredHash(
      providerAccountIdHash,
      'providerAccountIdHash',
    );
    return (_db.select(_db.connectorAccounts)..where(
          (t) =>
              t.provider.equals(safeProvider) &
              t.providerAccountIdHash.equals(safeHash),
        ))
        .getSingleOrNull();
  }

  Future<List<ConnectorAccount>> listAccounts({
    String? provider,
    Iterable<String>? statuses,
  }) {
    final query = _db.select(_db.connectorAccounts);
    if (provider != null) {
      query.where(
        (t) => t.provider.equals(_requiredIdentifier(provider, 'provider', 64)),
      );
    }
    if (statuses != null) {
      final safeStatuses = statuses.map(_accountStatus).toList();
      query.where((t) => t.status.isIn(safeStatuses));
    }
    query.orderBy([
      (t) => OrderingTerm.asc(t.provider),
      (t) => OrderingTerm.desc(t.updatedAt),
    ]);
    return query.get();
  }

  Future<bool> updateAccountStatus({
    required int accountId,
    required String status,
    String? lastErrorType,
    DateTime? lastAuthAt,
    DateTime? disconnectedAt,
  }) async {
    final count =
        await (_db.update(
          _db.connectorAccounts,
        )..where((t) => t.id.equals(accountId))).write(
          ConnectorAccountsCompanion(
            status: Value(_accountStatus(status)),
            lastErrorType: Value(
              _optionalIdentifier(lastErrorType, 'lastErrorType', 80),
            ),
            lastAuthAt: lastAuthAt == null
                ? const Value.absent()
                : Value(lastAuthAt),
            updatedAt: Value(DateTime.now()),
            disconnectedAt: Value(disconnectedAt),
          ),
        );
    return count > 0;
  }

  Future<int> markAccountsAuthRequired({String? provider, String? errorType}) {
    final query = _db.update(_db.connectorAccounts);
    if (provider != null) {
      query.where(
        (t) => t.provider.equals(_requiredIdentifier(provider, 'provider', 64)),
      );
    }
    return query.write(
      ConnectorAccountsCompanion(
        status: const Value(ConnectorAccountStatuses.authRequired),
        lastErrorType: Value(_optionalIdentifier(errorType, 'errorType', 80)),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  Future<bool> deleteAccount(int accountId) async {
    final count = await (_db.delete(
      _db.connectorAccounts,
    )..where((t) => t.id.equals(accountId))).go();
    return count > 0;
  }

  Future<bool> disconnectAccount(int accountId) => deleteAccount(accountId);

  Future<ConnectorItem> upsertItem({
    String? itemUuid,
    required int accountId,
    required String provider,
    required String itemType,
    required String providerItemIdHash,
    String? providerItemId,
    String? parentProviderItemId,
    String? parentProviderItemIdHash,
    String? threadProviderItemId,
    String? threadProviderItemIdHash,
    String? title,
    String? mimeType,
    DateTime? providerCreatedAt,
    DateTime? providerUpdatedAt,
    DateTime? lastSeenAt,
    String? snippet,
    String? stableHash,
    String? versionToken,
    bool isDeleted = false,
    DateTime? deletedAt,
    Map<String, dynamic>? metadata,
  }) {
    final safeUuid = itemUuid == null
        ? _uuid.v4()
        : _requiredIdentifier(itemUuid, 'itemUuid', 64);
    final safeProvider = _requiredIdentifier(provider, 'provider', 64);
    final safeItemType = _requiredIdentifier(itemType, 'itemType', 64);
    final safeItemHash = _requiredHash(
      providerItemIdHash,
      'providerItemIdHash',
    );
    final safeProviderItemId = _optionalRawProviderId(
      providerItemId,
      'providerItemId',
    );
    final safeParentItemId = _optionalRawProviderId(
      parentProviderItemId,
      'parentProviderItemId',
    );
    final safeParentHash = _optionalHash(
      parentProviderItemIdHash,
      'parentProviderItemIdHash',
    );
    final safeThreadItemId = _optionalRawProviderId(
      threadProviderItemId,
      'threadProviderItemId',
    );
    final safeThreadHash = _optionalHash(
      threadProviderItemIdHash,
      'threadProviderItemIdHash',
    );
    final safeTitle = _optionalText(title, 'title', 512);
    final safeMimeType = _optionalIdentifier(mimeType, 'mimeType', 127);
    final safeSnippet = _optionalText(
      snippet,
      'snippet',
      maxSnippetChars,
      maxBytes: maxSnippetBytes,
    );
    final safeStableHash = _optionalHash(stableHash, 'stableHash');
    final safeVersionToken = _optionalBoundedSecretFreeText(
      versionToken,
      'versionToken',
      512,
    );
    final safeMetadata = _metadataJson(
      metadata,
      maxItemMetadataBytes,
      'metadata',
    );

    return _db.transaction(() async {
      await _requireAccountProvider(accountId, safeProvider);
      final existing =
          await (_db.select(_db.connectorItems)
                ..where(
                  (t) =>
                      t.accountId.equals(accountId) &
                      t.itemType.equals(safeItemType) &
                      t.providerItemIdHash.equals(safeItemHash),
                )
                ..limit(1))
              .getSingleOrNull();
      final now = DateTime.now();
      final effectiveDeletedAt = isDeleted ? (deletedAt ?? now) : null;
      if (existing != null) {
        await (_db.update(
          _db.connectorItems,
        )..where((t) => t.id.equals(existing.id))).write(
          ConnectorItemsCompanion(
            provider: Value(safeProvider),
            itemType: Value(safeItemType),
            providerItemId: Value(safeProviderItemId),
            providerItemIdHash: Value(safeItemHash),
            parentProviderItemId: Value(safeParentItemId),
            parentProviderItemIdHash: Value(safeParentHash),
            threadProviderItemId: Value(safeThreadItemId),
            threadProviderItemIdHash: Value(safeThreadHash),
            title: Value(safeTitle),
            mimeType: Value(safeMimeType),
            providerCreatedAt: Value(providerCreatedAt),
            providerUpdatedAt: Value(providerUpdatedAt),
            lastSeenAt: Value(lastSeenAt ?? now),
            snippet: Value(safeSnippet),
            stableHash: Value(safeStableHash),
            versionToken: Value(safeVersionToken),
            isDeleted: Value(isDeleted),
            deletedAt: Value(effectiveDeletedAt),
            metadata: Value(safeMetadata),
          ),
        );
        final item = await getItem(
          accountId: accountId,
          itemUuid: existing.itemUuid,
          includeDeleted: true,
        );
        return item!;
      }

      final id = await _db
          .into(_db.connectorItems)
          .insert(
            ConnectorItemsCompanion.insert(
              itemUuid: safeUuid,
              accountId: accountId,
              provider: safeProvider,
              itemType: safeItemType,
              providerItemId: Value(safeProviderItemId),
              providerItemIdHash: safeItemHash,
              parentProviderItemId: Value(safeParentItemId),
              parentProviderItemIdHash: Value(safeParentHash),
              threadProviderItemId: Value(safeThreadItemId),
              threadProviderItemIdHash: Value(safeThreadHash),
              title: Value(safeTitle),
              mimeType: Value(safeMimeType),
              providerCreatedAt: Value(providerCreatedAt),
              providerUpdatedAt: Value(providerUpdatedAt),
              firstSeenAt: Value(now),
              lastSeenAt: Value(lastSeenAt ?? now),
              snippet: Value(safeSnippet),
              stableHash: Value(safeStableHash),
              versionToken: Value(safeVersionToken),
              isDeleted: Value(isDeleted),
              deletedAt: Value(effectiveDeletedAt),
              metadata: Value(safeMetadata),
            ),
          );
      return (_db.select(
        _db.connectorItems,
      )..where((t) => t.id.equals(id))).getSingle();
    });
  }

  Future<ConnectorItem?> getItem({
    required int accountId,
    required String itemUuid,
    bool includeDeleted = false,
  }) {
    final safeUuid = _requiredIdentifier(itemUuid, 'itemUuid', 64);
    final query = _db.select(_db.connectorItems)
      ..where(
        (t) => t.accountId.equals(accountId) & t.itemUuid.equals(safeUuid),
      );
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query.getSingleOrNull();
  }

  Future<ConnectorItem?> getItemByProviderHash({
    required int accountId,
    required String itemType,
    required String providerItemIdHash,
    bool includeDeleted = false,
  }) {
    final safeItemType = _requiredIdentifier(itemType, 'itemType', 64);
    final safeHash = _requiredHash(providerItemIdHash, 'providerItemIdHash');
    final query = _db.select(_db.connectorItems)
      ..where(
        (t) =>
            t.accountId.equals(accountId) &
            t.itemType.equals(safeItemType) &
            t.providerItemIdHash.equals(safeHash),
      );
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query.getSingleOrNull();
  }

  Future<List<ConnectorItem>> listItems({
    required int accountId,
    String? itemType,
    bool includeDeleted = false,
    int limit = 100,
  }) {
    final query = _db.select(_db.connectorItems)
      ..where((t) => t.accountId.equals(accountId));
    if (itemType != null) {
      query.where(
        (t) => t.itemType.equals(_requiredIdentifier(itemType, 'itemType', 64)),
      );
    }
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    query
      ..orderBy([
        (t) => OrderingTerm.desc(t.lastSeenAt),
        (t) => OrderingTerm.asc(t.title),
      ])
      ..limit(_safeLimit(limit));
    return query.get();
  }

  Future<bool> updateItemSnippet({
    required int accountId,
    required String itemUuid,
    String? snippet,
  }) async {
    final safeUuid = _requiredIdentifier(itemUuid, 'itemUuid', 64);
    final safeSnippet = _optionalText(
      snippet,
      'snippet',
      maxSnippetChars,
      maxBytes: maxSnippetBytes,
    );
    final count =
        await (_db.update(_db.connectorItems)..where(
              (t) =>
                  t.accountId.equals(accountId) & t.itemUuid.equals(safeUuid),
            ))
            .write(ConnectorItemsCompanion(snippet: Value(safeSnippet)));
    return count > 0;
  }

  Future<bool> markItemDeleted({
    required int accountId,
    required String itemUuid,
    DateTime? deletedAt,
  }) async {
    final safeUuid = _requiredIdentifier(itemUuid, 'itemUuid', 64);
    final count =
        await (_db.update(_db.connectorItems)..where(
              (t) =>
                  t.accountId.equals(accountId) & t.itemUuid.equals(safeUuid),
            ))
            .write(
              ConnectorItemsCompanion(
                isDeleted: const Value(true),
                deletedAt: Value(deletedAt ?? DateTime.now()),
              ),
            );
    return count > 0;
  }

  Future<int> cleanupStaleItems({
    required int accountId,
    required String itemType,
    required DateTime notSeenSince,
    DateTime? deletedAt,
    void Function()? checkCancelled,
  }) {
    final safeItemType = _requiredIdentifier(itemType, 'itemType', 64);
    return _db.transaction(() async {
      checkCancelled?.call();
      final count =
          await (_db.update(_db.connectorItems)..where(
                (t) =>
                    t.accountId.equals(accountId) &
                    t.itemType.equals(safeItemType) &
                    t.isDeleted.equals(false) &
                    t.lastSeenAt.isSmallerThanValue(notSeenSince),
              ))
              .write(
                ConnectorItemsCompanion(
                  isDeleted: const Value(true),
                  deletedAt: Value(deletedAt ?? DateTime.now()),
                ),
              );
      checkCancelled?.call();
      return count;
    });
  }

  Future<ConnectorSyncCursor> upsertCursor({
    required int accountId,
    required String provider,
    required String itemType,
    required String cursorKind,
    String? cursorToken,
    DateTime? cursorUpdatedAt,
    String status = ConnectorCursorStatuses.idle,
    DateTime? lastStartedAt,
    DateTime? lastCompletedAt,
    String? errorType,
    Map<String, dynamic>? metadata,
    DateTime? completedScanStartedAt,
    void Function()? checkCancelled,
  }) {
    final safeProvider = _requiredIdentifier(provider, 'provider', 64);
    final safeItemType = _requiredIdentifier(itemType, 'itemType', 64);
    final safeCursorKind = _requiredIdentifier(cursorKind, 'cursorKind', 64);
    final safeCursorToken = _optionalCursorToken(cursorToken);
    final safeStatus = _cursorStatus(status);
    final safeErrorType = _optionalIdentifier(errorType, 'errorType', 80);
    final safeMetadata = _metadataJson(
      metadata,
      maxCursorMetadataBytes,
      'metadata',
    );

    return _db.transaction(() async {
      checkCancelled?.call();
      await _requireAccountProvider(accountId, safeProvider);
      if (completedScanStartedAt != null) {
        // Removed rows and the completed cursor commit together. A cancelled
        // or failed settlement rolls back both, including nested cleanup.
        await cleanupStaleItems(
          accountId: accountId,
          itemType: safeItemType,
          notSeenSince: completedScanStartedAt,
          deletedAt: lastCompletedAt,
          checkCancelled: checkCancelled,
        );
      }
      final existing =
          await (_db.select(_db.connectorSyncCursors)
                ..where(
                  (t) =>
                      t.accountId.equals(accountId) &
                      t.itemType.equals(safeItemType) &
                      t.cursorKind.equals(safeCursorKind),
                )
                ..limit(1))
              .getSingleOrNull();
      final now = DateTime.now();
      if (existing != null) {
        await (_db.update(
          _db.connectorSyncCursors,
        )..where((t) => t.id.equals(existing.id))).write(
          ConnectorSyncCursorsCompanion(
            provider: Value(safeProvider),
            itemType: Value(safeItemType),
            cursorKind: Value(safeCursorKind),
            cursorToken: Value(safeCursorToken),
            cursorUpdatedAt: Value(cursorUpdatedAt),
            status: Value(safeStatus),
            lastStartedAt: Value(lastStartedAt),
            lastCompletedAt: Value(lastCompletedAt),
            errorType: Value(safeErrorType),
            metadata: Value(safeMetadata),
            updatedAt: Value(now),
          ),
        );
        final cursor = await getCursor(
          accountId: accountId,
          itemType: safeItemType,
          cursorKind: safeCursorKind,
        );
        checkCancelled?.call();
        return cursor!;
      }

      final id = await _db
          .into(_db.connectorSyncCursors)
          .insert(
            ConnectorSyncCursorsCompanion.insert(
              accountId: accountId,
              provider: safeProvider,
              itemType: safeItemType,
              cursorKind: safeCursorKind,
              cursorToken: Value(safeCursorToken),
              cursorUpdatedAt: Value(cursorUpdatedAt),
              status: Value(safeStatus),
              lastStartedAt: Value(lastStartedAt),
              lastCompletedAt: Value(lastCompletedAt),
              errorType: Value(safeErrorType),
              metadata: Value(safeMetadata),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      final cursor = await (_db.select(
        _db.connectorSyncCursors,
      )..where((t) => t.id.equals(id))).getSingle();
      checkCancelled?.call();
      return cursor;
    });
  }

  Future<ConnectorSyncCursor?> getCursor({
    required int accountId,
    required String itemType,
    required String cursorKind,
  }) {
    final safeItemType = _requiredIdentifier(itemType, 'itemType', 64);
    final safeCursorKind = _requiredIdentifier(cursorKind, 'cursorKind', 64);
    return (_db.select(_db.connectorSyncCursors)..where(
          (t) =>
              t.accountId.equals(accountId) &
              t.itemType.equals(safeItemType) &
              t.cursorKind.equals(safeCursorKind),
        ))
        .getSingleOrNull();
  }

  Future<List<ConnectorSyncCursor>> listCursors({
    required int accountId,
    String? status,
  }) {
    final query = _db.select(_db.connectorSyncCursors)
      ..where((t) => t.accountId.equals(accountId));
    if (status != null) {
      query.where((t) => t.status.equals(_cursorStatus(status)));
    }
    query.orderBy([
      (t) => OrderingTerm.asc(t.itemType),
      (t) => OrderingTerm.asc(t.cursorKind),
    ]);
    return query.get();
  }

  Future<bool> updateCursorStatus({
    required int accountId,
    required String itemType,
    required String cursorKind,
    required String status,
    String? errorType,
    DateTime? lastStartedAt,
    DateTime? lastCompletedAt,
  }) async {
    final count =
        await (_db.update(_db.connectorSyncCursors)..where(
              (t) =>
                  t.accountId.equals(accountId) &
                  t.itemType.equals(
                    _requiredIdentifier(itemType, 'itemType', 64),
                  ) &
                  t.cursorKind.equals(
                    _requiredIdentifier(cursorKind, 'cursorKind', 64),
                  ),
            ))
            .write(
              ConnectorSyncCursorsCompanion(
                status: Value(_cursorStatus(status)),
                errorType: Value(
                  _optionalIdentifier(errorType, 'errorType', 80),
                ),
                lastStartedAt: lastStartedAt == null
                    ? const Value.absent()
                    : Value(lastStartedAt),
                lastCompletedAt: lastCompletedAt == null
                    ? const Value.absent()
                    : Value(lastCompletedAt),
                updatedAt: Value(DateTime.now()),
              ),
            );
    return count > 0;
  }

  Future<bool> deleteCursor({
    required int accountId,
    required String itemType,
    required String cursorKind,
  }) async {
    final count =
        await (_db.delete(_db.connectorSyncCursors)..where(
              (t) =>
                  t.accountId.equals(accountId) &
                  t.itemType.equals(
                    _requiredIdentifier(itemType, 'itemType', 64),
                  ) &
                  t.cursorKind.equals(
                    _requiredIdentifier(cursorKind, 'cursorKind', 64),
                  ),
            ))
            .go();
    return count > 0;
  }

  Future<ConnectorAccount> _requireAccountProvider(
    int accountId,
    String provider,
  ) async {
    final account = await (_db.select(
      _db.connectorAccounts,
    )..where((t) => t.id.equals(accountId))).getSingleOrNull();
    if (account == null) {
      throw ArgumentError('accountId not found');
    }
    if (account.provider != provider) {
      throw ArgumentError('provider does not match account');
    }
    return account;
  }
}

String _accountStatus(String status) {
  final safe = _requiredIdentifier(status, 'status', 32);
  if (!ConnectorAccountStatuses.allowed.contains(safe)) {
    throw ArgumentError('Invalid connector account status');
  }
  return safe;
}

String _cursorStatus(String status) {
  final safe = _requiredIdentifier(status, 'status', 32);
  if (!ConnectorCursorStatuses.allowed.contains(safe)) {
    throw ArgumentError('Invalid connector cursor status');
  }
  return safe;
}

String _requiredIdentifier(String value, String field, int maxChars) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError('$field is required');
  }
  if (trimmed.length > maxChars || _hasControlChars(trimmed)) {
    throw ArgumentError('Invalid $field');
  }
  if (_containsUrlWithQuery(trimmed) || _isBearerLikeSecret(trimmed)) {
    throw ArgumentError('Unsafe $field');
  }
  return trimmed;
}

String? _optionalIdentifier(String? value, String field, int maxChars) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return _requiredIdentifier(trimmed, field, maxChars);
}

String _requiredHash(String value, String field) {
  final trimmed = _requiredIdentifier(value, field, 128);
  if (trimmed.contains('@') ||
      trimmed.contains('://') ||
      trimmed.contains('?') ||
      trimmed.contains('&') ||
      trimmed.contains('\\')) {
    throw ArgumentError('Invalid $field');
  }
  return trimmed;
}

String? _optionalHash(String? value, String field) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return _requiredHash(trimmed, field);
}

String? _optionalText(
  String? value,
  String field,
  int maxChars, {
  int? maxBytes,
}) {
  if (value == null) return null;
  final normalized = _normalizeText(value);
  if (normalized.isEmpty) return null;
  if (normalized.length > maxChars) {
    throw ArgumentError('$field is too long');
  }
  if (maxBytes != null && utf8.encode(normalized).length > maxBytes) {
    throw ArgumentError('$field exceeds byte limit');
  }
  if (_containsUrlWithQuery(normalized) || _isBearerLikeSecret(normalized)) {
    throw ArgumentError('Unsafe $field');
  }
  return normalized;
}

String? _optionalBoundedSecretFreeText(
  String? value,
  String field,
  int maxChars,
) {
  final normalized = _optionalText(value, field, maxChars);
  if (normalized == null) return null;
  if (_isBearerLikeSecret(normalized)) {
    throw ArgumentError('Unsafe $field');
  }
  return normalized;
}

String? _optionalRawProviderId(String? value, String field) {
  final normalized = _optionalText(value, field, 512);
  if (normalized == null) return null;
  if (normalized.contains('?') ||
      normalized.contains('&') ||
      normalized.contains('://')) {
    throw ArgumentError('Unsafe $field');
  }
  return normalized;
}

String? _optionalCursorToken(String? value) {
  final normalized = _optionalText(value, 'cursorToken', 2048);
  if (normalized == null) return null;
  if (!_isSecureStoragePointer(normalized)) {
    throw ArgumentError('Unsafe cursorToken');
  }
  return normalized;
}

String _scopesJson(List<String> scopes) {
  final safeScopes = <String>[];
  for (final scope in scopes) {
    final safe = normalizeConnectorScope(scope);
    if (safe == null) continue;
    safeScopes.add(safe);
  }
  final encoded = jsonEncode(safeScopes);
  if (utf8.encode(encoded).length >
      ConnectorMetadataRepository.maxAccountMetadataBytes) {
    throw ArgumentError('grantedScopesJson exceeds byte limit');
  }
  return encoded;
}

String? _metadataJson(
  Map<String, dynamic>? metadata,
  int maxBytes,
  String field,
) {
  if (metadata == null || metadata.isEmpty) return null;
  _validateJsonValue(metadata, field, 0);
  final encoded = jsonEncode(metadata);
  if (utf8.encode(encoded).length > maxBytes) {
    throw ArgumentError('$field exceeds byte limit');
  }
  return encoded;
}

void _validateJsonValue(Object? value, String field, int depth) {
  if (depth > 6) {
    throw ArgumentError('$field is too deep');
  }
  if (value == null || value is num || value is bool) return;
  if (value is String) {
    final normalized = _normalizeText(value);
    if (_hasControlChars(value)) {
      throw ArgumentError('Unsafe $field');
    }
    if (_containsUrlWithQuery(normalized) || _isBearerLikeSecret(normalized)) {
      throw ArgumentError('Unsafe $field');
    }
    return;
  }
  if (value is List) {
    for (final item in value) {
      _validateJsonValue(item, field, depth + 1);
    }
    return;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      final key = entry.key.toString();
      if (_isSensitiveMetadataKey(key)) {
        throw ArgumentError('Unsafe $field key');
      }
      _validateJsonValue(entry.value, field, depth + 1);
    }
    return;
  }
  throw ArgumentError('Unsupported $field value');
}

bool _isSensitiveMetadataKey(String key) {
  final normalized = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  const exact = {
    'authorization',
    'body',
    'content',
    'cookie',
    'credentials',
    'credential',
    'payload',
    'password',
    'prompt',
    'secret',
    'session',
    'token',
  };
  if (exact.contains(normalized)) return true;
  for (final fragment in const [
    'accesstoken',
    'apikey',
    'bearer',
    'documentbody',
    'extractedtext',
    'filecontent',
    'idtoken',
    'mailbody',
    'ocrtext',
    'privatekey',
    'rawpayload',
    'refreshtoken',
    'toolpayload',
    'toolresult',
  ]) {
    if (normalized.contains(fragment)) return true;
  }
  return false;
}

String _normalizeText(String value) {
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
  return buffer.toString().trim();
}

bool _hasControlChars(String value) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return true;
  }
  return false;
}

bool _containsUrlWithQuery(String value) {
  for (final match in RegExp(
    r'https?://\S+',
    caseSensitive: false,
  ).allMatches(value)) {
    final uri = Uri.tryParse(match.group(0)!);
    if (uri != null && uri.hasQuery) return true;
  }
  return false;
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
  final jwtLike = RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  );
  return jwtLike.hasMatch(value);
}

bool _isSecureStoragePointer(String value) {
  final lower = value.toLowerCase();
  return lower.startsWith('secure-storage:') || lower.startsWith('secure://');
}

int _safeLimit(int limit) {
  if (limit < 1) return 1;
  if (limit > 500) return 500;
  return limit;
}
