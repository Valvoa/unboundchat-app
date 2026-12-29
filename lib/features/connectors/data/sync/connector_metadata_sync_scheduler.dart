// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/models/connector_models.dart';
import '../../domain/models/connector_secret_models.dart';
import '../google/google_connector_metadata_sync_clients.dart';
import '../repositories/connector_metadata_repository.dart';
import '../repositories/connector_secure_account_store.dart';
import 'connector_metadata_item_upserter.dart';
import 'connector_metadata_sync_models.dart';

final connectorMetadataSyncSchedulerProvider =
    Provider<ConnectorMetadataSyncScheduler>((ref) {
      return ConnectorMetadataSyncScheduler(
        metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
        metadataItemUpserter: ref.watch(connectorMetadataItemUpserterProvider),
        secureAccountStore: ref.watch(connectorSecureAccountStoreProvider),
        logger: ref.watch(appLoggerProvider),
        clients: [
          ref.watch(googleGmailMetadataSyncClientProvider),
          ref.watch(googleDriveMetadataSyncClientProvider),
        ],
      );
    });

class ConnectorMetadataSyncScheduler {
  ConnectorMetadataSyncScheduler({
    required ConnectorMetadataRepository metadataRepository,
    ConnectorMetadataItemUpserter? metadataItemUpserter,
    required ConnectorSecureAccountStore secureAccountStore,
    required AppLogger logger,
    required Iterable<ConnectorMetadataProviderClient> clients,
    DateTime Function()? now,
  }) : _metadataRepository = metadataRepository,
       _metadataItemUpserter =
           metadataItemUpserter ??
           ConnectorMetadataItemUpserter(
             metadataRepository: metadataRepository,
             now: now ?? DateTime.now,
           ),
       _secureAccountStore = secureAccountStore,
       _logger = logger,
       _clients = _groupClients(clients),
       _now = now ?? DateTime.now;

  final ConnectorMetadataRepository _metadataRepository;
  final ConnectorMetadataItemUpserter _metadataItemUpserter;
  final ConnectorSecureAccountStore _secureAccountStore;
  final AppLogger _logger;
  final Map<ConnectorProviderType, List<ConnectorMetadataProviderClient>>
  _clients;
  final DateTime Function() _now;

  bool _isRunning = false;
  ConnectorMetadataSyncCancellationToken? _activeToken;

  Future<ConnectorMetadataSyncResult> refreshAll({
    ConnectorMetadataSyncTrigger trigger = ConnectorMetadataSyncTrigger.manual,
    Set<ConnectorProviderType>? providers,
    int? accountId,
    int pageSize = connectorMetadataSyncDefaultPageSize,
    int maxPagesPerJob = connectorMetadataSyncDefaultMaxPagesPerJob,
    bool ignoreBackoff = false,
    ConnectorMetadataSyncCancellationToken? cancellationToken,
  }) {
    return refresh(
      ConnectorMetadataSyncRequest(
        trigger: trigger,
        providers: providers,
        accountId: accountId,
        pageSize: pageSize,
        maxPagesPerJob: maxPagesPerJob,
        ignoreBackoff: ignoreBackoff,
      ),
      cancellationToken: cancellationToken,
    );
  }

  Future<ConnectorMetadataSyncResult> refresh(
    ConnectorMetadataSyncRequest request, {
    ConnectorMetadataSyncCancellationToken? cancellationToken,
  }) async {
    if (_isRunning) {
      _logger.event(
        LogEvents.syncConnectorMetadataRunObserved,
        fields: {
          'trigger': LogValue.name(request.trigger),
          'state': LogValue.token('already_running'),
        },
      );
      return ConnectorMetadataSyncResult(
        trigger: request.trigger,
        jobs: const [],
        duration: Duration.zero,
        alreadyRunning: true,
      );
    }

    final stopwatch = Stopwatch()..start();
    final token = cancellationToken ?? ConnectorMetadataSyncCancellationToken();
    _activeToken = token;
    _isRunning = true;
    final jobs = <ConnectorMetadataSyncJobSummary>[];

    try {
      final pageSize = _boundedPageSize(request.pageSize);
      final maxPagesPerJob = _boundedMaxPages(request.maxPagesPerJob);
      final accounts = await _metadataRepository.listAccounts(
        statuses: const [ConnectorAccountStatuses.connected],
      );

      for (final account in accounts) {
        token.throwIfCancelled();
        if (request.accountId != null && account.id != request.accountId) {
          continue;
        }
        if (account.disconnectedAt != null) continue;

        final provider = ConnectorProviderType.fromStorageValue(
          account.provider,
        );
        if (provider == ConnectorProviderType.unknown) continue;
        final requestedProviders = request.providers;
        if (requestedProviders != null &&
            !requestedProviders.contains(provider)) {
          continue;
        }

        final clients = _clients[provider] ?? const [];
        for (final client in clients) {
          for (final kind in client.supportedItemKinds) {
            final summary = await _runJob(
              request: request,
              pageSize: pageSize,
              maxPagesPerJob: maxPagesPerJob,
              account: account,
              provider: provider,
              itemKind: kind,
              client: client,
              cancellationToken: token,
            );
            jobs.add(summary);
          }
        }
      }
    } on ConnectorMetadataSyncCancelled {
      _logger.event(
        LogEvents.syncConnectorMetadataRunObserved,
        fields: {
          'trigger': LogValue.name(request.trigger),
          'state': LogValue.token('cancelled'),
        },
      );
    } finally {
      stopwatch.stop();
      if (identical(_activeToken, token)) {
        _activeToken = null;
      }
      _isRunning = false;
    }

    final result = ConnectorMetadataSyncResult(
      trigger: request.trigger,
      jobs: List.unmodifiable(jobs),
      duration: stopwatch.elapsed,
    );
    _logger.event(
      LogEvents.syncConnectorMetadataRunObserved,
      fields: {
        'trigger': LogValue.name(request.trigger),
        'state': LogValue.token('finished'),
        'jobCount': LogValue.count(result.totalJobs),
        'completedCount': LogValue.count(result.completedJobs),
        'failedCount': LogValue.count(result.failedJobs),
        'backoffCount': LogValue.count(result.skippedBackoffJobs),
        'cancelledCount': LogValue.count(result.cancelledJobs),
        'itemCount': LogValue.count(result.itemsUpserted),
        'pageCount': LogValue.count(result.pagesFetched),
        'elapsedMs': LogValue.elapsed(result.duration),
      },
    );
    return result;
  }

  void cancelActiveSyncs() {
    _activeToken?.cancel();
  }

  Future<ConnectorMetadataSyncJobSummary> _runJob({
    required ConnectorMetadataSyncRequest request,
    required int pageSize,
    required int maxPagesPerJob,
    required ConnectorAccount account,
    required ConnectorProviderType provider,
    required ConnectorItemKind itemKind,
    required ConnectorMetadataProviderClient client,
    required ConnectorMetadataSyncCancellationToken cancellationToken,
  }) async {
    final stopwatch = Stopwatch()..start();
    final startedAt = _now();
    ConnectorSyncCursor? existingCursor;
    var existingMetadata = const _CursorSyncMetadata();
    var pagesFetched = 0;
    var itemsUpserted = 0;
    var lastPageSize = 0;
    _logger.event(
      LogEvents.syncConnectorMetadataJobObserved,
      fields: {
        'provider': LogValue.name(provider),
        'itemKind': LogValue.name(itemKind),
        'state': LogValue.token('started'),
      },
    );

    try {
      existingCursor = await _metadataRepository.getCursor(
        accountId: account.id,
        itemType: itemKind.storageValue,
        cursorKind: connectorMetadataCursorKind,
      );
      existingMetadata = _CursorSyncMetadata.fromJson(existingCursor?.metadata);

      if (!request.ignoreBackoff &&
          existingMetadata.nextRetryAt != null &&
          existingMetadata.nextRetryAt!.isAfter(startedAt)) {
        stopwatch.stop();
        _logger.event(
          LogEvents.syncConnectorMetadataJobObserved,
          fields: {
            'provider': LogValue.name(provider),
            'itemKind': LogValue.name(itemKind),
            'state': LogValue.token('skipped_backoff'),
          },
        );
        return ConnectorMetadataSyncJobSummary(
          provider: provider,
          itemKind: itemKind,
          status: ConnectorMetadataSyncJobStatus.skippedBackoff,
          itemsUpserted: 0,
          pagesFetched: 0,
          duration: stopwatch.elapsed,
          errorType: existingCursor?.errorType,
        );
      }

      final activeAccount = await _loadActiveAccount(account.id, provider);
      if (activeAccount == null) {
        stopwatch.stop();
        return _cancelledSummary(
          provider: provider,
          itemKind: itemKind,
          duration: stopwatch.elapsed,
        );
      }

      await _upsertCursor(
        account: activeAccount,
        provider: provider,
        itemKind: itemKind,
        cursorTokenPointer: existingCursor?.cursorToken,
        cursorUpdatedAt: existingCursor?.cursorUpdatedAt,
        status: ConnectorCursorStatuses.syncing,
        lastStartedAt: startedAt,
        lastCompletedAt: existingCursor?.lastCompletedAt,
        errorType: null,
        metadata: existingMetadata.copyWith(lastStatus: 'syncing').toJson(),
      );

      final cursorRef = ConnectorSecretRef.cursorToken(
        provider: provider,
        accountUuid: activeAccount.accountUuid,
        itemKind: itemKind,
        cursorKind: connectorMetadataCursorKind,
      );
      var cursorToken = existingCursor?.cursorToken == null
          ? null
          : await _secureAccountStore.read(cursorRef);
      // The head refresh and historical scan share the existing bounded budget.
      // A one-page budget alternates them to avoid starving either direction.
      final resumeCursor = cursorToken;
      var scanStartedAt = cursorToken == null
          ? _scanBoundary(startedAt)
          : existingMetadata.scanStartedAt;
      var headRefreshPending = existingMetadata.headRefreshPending;
      var refreshingHead =
          cursorToken != null && (maxPagesPerJob > 1 || headRefreshPending);
      if (refreshingHead) cursorToken = null;
      _logger.event(
        LogEvents.syncConnectorMetadataJobObserved,
        fields: {
          'provider': LogValue.name(provider),
          'itemKind': LogValue.name(itemKind),
          'state': LogValue.token('page_plan'),
          'headRefresh': LogValue.flag(refreshingHead),
          'resumingScan': LogValue.flag(resumeCursor != null),
          'pageBudget': LogValue.count(maxPagesPerJob),
        },
      );

      while (pagesFetched < maxPagesPerJob) {
        cancellationToken.throwIfCancelled();
        final stillActive = await _loadActiveAccount(account.id, provider);
        if (stillActive == null) {
          stopwatch.stop();
          return _cancelledSummary(
            provider: provider,
            itemKind: itemKind,
            duration: stopwatch.elapsed,
          );
        }

        final page = await client.fetchMetadataPage(
          ConnectorMetadataPageRequest(
            account: _accountForSync(stillActive, provider),
            itemKind: itemKind,
            pageSize: pageSize,
            cursorToken: cursorToken,
            cancellationToken: cancellationToken,
          ),
        );

        cancellationToken.throwIfCancelled();
        final writeAccount = await _loadActiveAccount(account.id, provider);
        if (writeAccount == null) {
          stopwatch.stop();
          return _cancelledSummary(
            provider: provider,
            itemKind: itemKind,
            duration: stopwatch.elapsed,
          );
        }

        lastPageSize = page.items.length;
        for (final item in page.items) {
          cancellationToken.throwIfCancelled();
          if (item.kind != itemKind) continue;
          await _metadataItemUpserter.upsert(
            account: writeAccount,
            provider: provider,
            item: item,
            observedAt: startedAt,
          );
          itemsUpserted++;
        }

        pagesFetched++;
        final nextCursor = _normalizedCursorToken(page.nextCursorToken);
        if (refreshingHead) {
          refreshingHead = false;
          if (nextCursor == null) {
            // The whole collection now fits in the head page.
            scanStartedAt = _scanBoundary(startedAt);
            cursorToken = null;
            break;
          }
          cursorToken = resumeCursor;
          headRefreshPending = false;
        } else {
          cursorToken = nextCursor;
          headRefreshPending = true;
          if (cursorToken == null) break;
        }
      }

      final completedAt = _now();
      String? cursorTokenPointer;
      if (cursorToken == null) {
        await _secureAccountStore.delete(cursorRef);
      } else {
        await _secureAccountStore.save(cursorRef, cursorToken);
        cursorTokenPointer = cursorRef.pointer;
      }

      cancellationToken.throwIfCancelled();
      await _upsertCursor(
        account: activeAccount,
        provider: provider,
        itemKind: itemKind,
        cursorTokenPointer: cursorTokenPointer,
        completedScanStartedAt: cursorToken == null ? scanStartedAt : null,
        checkCancelled: cancellationToken.throwIfCancelled,
        cursorUpdatedAt: completedAt,
        status: ConnectorCursorStatuses.idle,
        lastStartedAt: startedAt,
        lastCompletedAt: completedAt,
        errorType: null,
        metadata: _CursorSyncMetadata(
          failureCount: 0,
          lastPageSize: lastPageSize,
          lastItemCount: itemsUpserted,
          pagesFetched: pagesFetched,
          scanStartedAt: cursorToken == null ? null : scanStartedAt,
          headRefreshPending: headRefreshPending,
          lastStatus: 'completed',
          trigger: request.trigger.storageValue,
        ).toJson(),
      );

      stopwatch.stop();
      _logger.event(
        LogEvents.syncConnectorMetadataJobOk,
        fields: {
          'provider': LogValue.name(provider),
          'itemKind': LogValue.name(itemKind),
          'itemCount': LogValue.count(itemsUpserted),
          'pageCount': LogValue.count(pagesFetched),
          'scanComplete': LogValue.flag(cursorToken == null),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return ConnectorMetadataSyncJobSummary(
        provider: provider,
        itemKind: itemKind,
        status: ConnectorMetadataSyncJobStatus.completed,
        itemsUpserted: itemsUpserted,
        pagesFetched: pagesFetched,
        duration: stopwatch.elapsed,
      );
    } on ConnectorMetadataSyncCancelled {
      final stillActive = await _loadActiveAccount(account.id, provider);
      if (stillActive != null) {
        await _upsertCursor(
          account: stillActive,
          provider: provider,
          itemKind: itemKind,
          cursorTokenPointer: existingCursor?.cursorToken,
          cursorUpdatedAt: existingCursor?.cursorUpdatedAt,
          status: ConnectorCursorStatuses.idle,
          lastStartedAt: startedAt,
          lastCompletedAt: existingCursor?.lastCompletedAt,
          errorType: null,
          metadata: existingMetadata
              .copyWith(
                lastStatus: 'cancelled',
                trigger: request.trigger.storageValue,
              )
              .toJson(),
        );
      }
      stopwatch.stop();
      _logger.event(
        LogEvents.syncConnectorMetadataJobObserved,
        fields: {
          'provider': LogValue.name(provider),
          'itemKind': LogValue.name(itemKind),
          'state': LogValue.token('cancelled'),
          'itemCount': LogValue.count(itemsUpserted),
          'pageCount': LogValue.count(pagesFetched),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return _cancelledSummary(
        provider: provider,
        itemKind: itemKind,
        itemsUpserted: itemsUpserted,
        pagesFetched: pagesFetched,
        duration: stopwatch.elapsed,
      );
    } catch (error) {
      final errorType = _safeErrorType(error);
      final failureCount = existingMetadata.failureCount + 1;
      final failedAt = _now();
      final nextRetryAt = failedAt.add(_backoffForFailure(failureCount));
      final stillActive = await _loadActiveAccount(account.id, provider);
      if (stillActive != null) {
        if (_marksAccountAuthRequired(errorType)) {
          await _metadataRepository.updateAccountStatus(
            accountId: account.id,
            status: ConnectorAccountStatuses.authRequired,
            lastErrorType: errorType.storageValue,
          );
        }
        await _upsertCursor(
          account: stillActive,
          provider: provider,
          itemKind: itemKind,
          cursorTokenPointer: existingCursor?.cursorToken,
          cursorUpdatedAt: existingCursor?.cursorUpdatedAt,
          status: ConnectorCursorStatuses.error,
          lastStartedAt: startedAt,
          lastCompletedAt: existingCursor?.lastCompletedAt,
          errorType: errorType.storageValue,
          metadata: _CursorSyncMetadata(
            scanStartedAt: existingMetadata.scanStartedAt,
            headRefreshPending: existingMetadata.headRefreshPending,
            failureCount: failureCount,
            nextRetryAt: nextRetryAt,
            lastPageSize: lastPageSize,
            lastItemCount: itemsUpserted,
            pagesFetched: pagesFetched,
            lastStatus: 'failed',
            trigger: request.trigger.storageValue,
          ).toJson(),
        );
      }
      stopwatch.stop();
      _logger.event(
        LogEvents.syncConnectorMetadataJobDegraded,
        fields: {
          'provider': LogValue.name(provider),
          'itemKind': LogValue.name(itemKind),
          if (error is! ConnectorMetadataSyncException) ...{
            'metadataSyncType': LogValue.name(errorType),
            'errorCode': LogValue.errorCode(
              ConnectorMetadataSyncException(errorType).errorCode,
            ),
          },
          'itemCount': LogValue.count(itemsUpserted),
          'pageCount': LogValue.count(pagesFetched),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          if (error is ConnectorMetadataSyncException) ...error.fields,
        },
        error: error,
      );
      return ConnectorMetadataSyncJobSummary(
        provider: provider,
        itemKind: itemKind,
        status: ConnectorMetadataSyncJobStatus.failed,
        itemsUpserted: itemsUpserted,
        pagesFetched: pagesFetched,
        duration: stopwatch.elapsed,
        errorType: errorType.storageValue,
      );
    }
  }

  Future<ConnectorAccount?> _loadActiveAccount(
    int accountId,
    ConnectorProviderType provider,
  ) async {
    final account = await _metadataRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null) return null;
    if (account.status != ConnectorAccountStatuses.connected) return null;
    final accountProvider = ConnectorProviderType.fromStorageValue(
      account.provider,
    );
    if (accountProvider != provider) return null;
    return account;
  }

  ConnectorMetadataSyncAccount _accountForSync(
    ConnectorAccount account,
    ConnectorProviderType provider,
  ) {
    return ConnectorMetadataSyncAccount(
      id: account.id,
      accountUuid: account.accountUuid,
      providerAccountIdHash: account.providerAccountIdHash,
      provider: provider,
      grantedScopes: decodeConnectorScopes(account.grantedScopesJson),
    );
  }

  Future<void> _upsertCursor({
    required ConnectorAccount account,
    DateTime? completedScanStartedAt,
    void Function()? checkCancelled,
    required ConnectorProviderType provider,
    required ConnectorItemKind itemKind,
    required String? cursorTokenPointer,
    required DateTime? cursorUpdatedAt,
    required String status,
    required DateTime? lastStartedAt,
    required DateTime? lastCompletedAt,
    required String? errorType,
    required Map<String, dynamic>? metadata,
  }) async {
    await _metadataRepository.upsertCursor(
      completedScanStartedAt: completedScanStartedAt,
      checkCancelled: checkCancelled,
      accountId: account.id,
      provider: provider.storageValue,
      itemType: itemKind.storageValue,
      cursorKind: connectorMetadataCursorKind,
      cursorToken: cursorTokenPointer,
      cursorUpdatedAt: cursorUpdatedAt,
      status: status,
      lastStartedAt: lastStartedAt,
      lastCompletedAt: lastCompletedAt,
      errorType: errorType,
      metadata: metadata,
    );
  }

  ConnectorMetadataSyncJobSummary _cancelledSummary({
    required ConnectorProviderType provider,
    required ConnectorItemKind itemKind,
    required Duration duration,
    int itemsUpserted = 0,
    int pagesFetched = 0,
  }) {
    return ConnectorMetadataSyncJobSummary(
      provider: provider,
      itemKind: itemKind,
      status: ConnectorMetadataSyncJobStatus.cancelled,
      itemsUpserted: itemsUpserted,
      pagesFetched: pagesFetched,
      duration: duration,
      errorType: ConnectorMetadataSyncErrorType.cancelled.storageValue,
    );
  }
}

Map<ConnectorProviderType, List<ConnectorMetadataProviderClient>> _groupClients(
  Iterable<ConnectorMetadataProviderClient> clients,
) {
  final grouped =
      <ConnectorProviderType, List<ConnectorMetadataProviderClient>>{};
  for (final client in clients) {
    if (client.provider == ConnectorProviderType.unknown) continue;
    grouped.putIfAbsent(client.provider, () => []).add(client);
  }
  return Map.unmodifiable(grouped);
}

ConnectorMetadataSyncErrorType _safeErrorType(Object error) {
  if (error is ConnectorMetadataSyncException) return error.type;
  if (error is ConnectorMetadataSyncCancelled) {
    return ConnectorMetadataSyncErrorType.cancelled;
  }
  if (error is ArgumentError || error is FormatException) {
    return ConnectorMetadataSyncErrorType.validation;
  }
  return ConnectorMetadataSyncErrorType.providerError;
}

bool _marksAccountAuthRequired(ConnectorMetadataSyncErrorType errorType) {
  return switch (errorType) {
    ConnectorMetadataSyncErrorType.notConnected ||
    ConnectorMetadataSyncErrorType.scopeMissing ||
    ConnectorMetadataSyncErrorType.authUnavailable ||
    // Token-level provider 403: reconnecting/re-granting fixes it. A
    // disabled API (apiDisabled) deliberately does NOT mark auth-required —
    // reconnecting cannot fix a Cloud-project configuration problem.
    ConnectorMetadataSyncErrorType.permissionDenied => true,
    _ => false,
  };
}

Duration _backoffForFailure(int failureCount) {
  if (failureCount <= 1) return const Duration(minutes: 1);
  if (failureCount == 2) return const Duration(minutes: 5);
  if (failureCount == 3) return const Duration(minutes: 15);
  return const Duration(hours: 1);
}

int _boundedPageSize(int value) {
  if (value < 1) return 1;
  if (value > connectorMetadataSyncMaxPageSize) {
    return connectorMetadataSyncMaxPageSize;
  }
  return value;
}

int _boundedMaxPages(int value) {
  if (value < 1) return 1;
  if (value > connectorMetadataSyncMaxPagesPerJob) {
    return connectorMetadataSyncMaxPagesPerJob;
  }
  return value;
}

// Drift stores DateTimes in whole seconds. Round down so a row observed in
// this scan can never look older than its boundary after persistence.
DateTime _scanBoundary(DateTime value) => DateTime.fromMillisecondsSinceEpoch(
  (value.millisecondsSinceEpoch ~/ 1000) * 1000,
  isUtc: true,
);

String? _normalizedCursorToken(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String? _safeText(String? value, {required int maxChars, int? maxBytes}) {
  final normalized = _normalizeText(value);
  if (normalized == null) return null;
  if (_containsUrlWithQuery(normalized) || _isBearerLikeSecret(normalized)) {
    return null;
  }

  var bounded = normalized;
  if (bounded.length > maxChars) {
    bounded = bounded.substring(0, maxChars).trim();
  }
  if (maxBytes != null) {
    while (bounded.isNotEmpty && utf8.encode(bounded).length > maxBytes) {
      bounded = bounded.substring(0, bounded.length - 1).trim();
    }
  }
  return bounded.isEmpty ? null : bounded;
}

String? _normalizeText(String? value) {
  if (value == null) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x09 || code == 0x20) {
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
  return RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  ).hasMatch(value);
}

class _CursorSyncMetadata {
  const _CursorSyncMetadata({
    this.failureCount = 0,
    this.nextRetryAt,
    this.lastPageSize,
    this.lastItemCount,
    this.pagesFetched,
    this.lastStatus,
    this.trigger,
    this.scanStartedAt,
    this.headRefreshPending = true,
  });

  factory _CursorSyncMetadata.fromJson(String? encoded) {
    if (encoded == null || encoded.isEmpty) {
      return const _CursorSyncMetadata();
    }
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map<String, dynamic>) {
        return const _CursorSyncMetadata();
      }
      return _CursorSyncMetadata(
        scanStartedAt: _dateValue(decoded['scanStartedAt']),
        headRefreshPending: decoded['headRefreshPending'] != false,
        failureCount: _intValue(decoded['failureCount']),
        nextRetryAt: _dateValue(decoded['nextRetryAt']),
        lastPageSize: _nullableIntValue(decoded['lastPageSize']),
        lastItemCount: _nullableIntValue(decoded['lastItemCount']),
        pagesFetched: _nullableIntValue(decoded['pagesFetched']),
        lastStatus: _stringValue(decoded['lastStatus']),
        trigger: _stringValue(decoded['trigger']),
      );
    } on FormatException {
      return const _CursorSyncMetadata();
    }
  }

  final DateTime? scanStartedAt;
  final bool headRefreshPending;
  final int failureCount;
  final DateTime? nextRetryAt;
  final int? lastPageSize;
  final int? lastItemCount;
  final int? pagesFetched;
  final String? lastStatus;
  final String? trigger;

  _CursorSyncMetadata copyWith({
    int? failureCount,
    DateTime? nextRetryAt,
    int? lastPageSize,
    int? lastItemCount,
    int? pagesFetched,
    String? lastStatus,
    String? trigger,
  }) {
    return _CursorSyncMetadata(
      scanStartedAt: scanStartedAt,
      headRefreshPending: headRefreshPending,
      failureCount: failureCount ?? this.failureCount,
      nextRetryAt: nextRetryAt ?? this.nextRetryAt,
      lastPageSize: lastPageSize ?? this.lastPageSize,
      lastItemCount: lastItemCount ?? this.lastItemCount,
      pagesFetched: pagesFetched ?? this.pagesFetched,
      lastStatus: lastStatus ?? this.lastStatus,
      trigger: trigger ?? this.trigger,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (scanStartedAt != null)
        'scanStartedAt': scanStartedAt!.toIso8601String(),
      'headRefreshPending': headRefreshPending,
      'failureCount': failureCount,
      if (nextRetryAt != null) 'nextRetryAt': nextRetryAt!.toIso8601String(),
      if (lastPageSize != null) 'lastPageSize': lastPageSize,
      if (lastItemCount != null) 'lastItemCount': lastItemCount,
      if (pagesFetched != null) 'pagesFetched': pagesFetched,
      if (lastStatus != null) 'lastStatus': lastStatus,
      if (trigger != null) 'trigger': trigger,
    };
  }
}

int _intValue(Object? value) {
  if (value is int && value >= 0) return value;
  return 0;
}

int? _nullableIntValue(Object? value) {
  if (value is int && value >= 0) return value;
  return null;
}

DateTime? _dateValue(Object? value) {
  if (value is! String) return null;
  return DateTime.tryParse(value);
}

String? _stringValue(Object? value) {
  if (value is! String) return null;
  return _safeText(value, maxChars: 80);
}
