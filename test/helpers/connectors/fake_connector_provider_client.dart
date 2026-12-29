// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import 'fake_connector_fixtures.dart';

enum FakeConnectorProviderOperation {
  authenticate,
  listMetadata,
  searchMetadata,
  fetchContent,
  draftExternalAction,
  executeExternalAction,
}

typedef FakeConnectorLatencyHook =
    FutureOr<void> Function(
      FakeConnectorProviderOperation operation,
      Duration requestedDelay,
    );

abstract interface class FakeConnectorProviderClient {
  List<FakeConnectorProviderCall> get capturedCalls;

  void failNext(FakeConnectorProviderOperation operation, {Object? error});

  Future<FakeConnectorAuthenticationResult> authenticate(
    FakeConnectorAuthenticateRequest request,
  );

  Future<List<FakeConnectorMetadataItem>> listMetadata(
    FakeConnectorMetadataListRequest request,
  );

  Future<List<FakeConnectorMetadataItem>> searchMetadata(
    FakeConnectorMetadataSearchRequest request,
  );

  Future<FakeConnectorContentFetchResult> fetchContent(
    FakeConnectorContentFetchRequest request,
  );

  Future<FakeConnectorExternalActionDraftResult> draftExternalAction(
    FakeConnectorExternalActionDraftRequest request,
  );

  Future<FakeConnectorExternalActionExecutionResult> executeExternalAction(
    FakeConnectorExternalActionExecutionRequest request,
  );
}

class FakeConnectorProviderException implements Exception {
  const FakeConnectorProviderException(this.operation, this.safeMessage);

  final FakeConnectorProviderOperation operation;
  final String safeMessage;

  @override
  String toString() {
    return 'FakeConnectorProviderException('
        'operation: ${operation.name}, safeMessage: $safeMessage)';
  }
}

class FakeConnectorProviderCall {
  const FakeConnectorProviderCall({
    required this.operation,
    required this.providerId,
    this.accountId,
    this.itemId,
    this.query,
    this.limit,
    this.actionType,
    this.draftId,
  });

  final FakeConnectorProviderOperation operation;
  final FakeConnectorProviderId providerId;
  final String? accountId;
  final String? itemId;
  final String? query;
  final int? limit;
  final AgentExternalActionType? actionType;
  final String? draftId;

  @override
  String toString() {
    return 'FakeConnectorProviderCall('
        'operation: ${operation.name}, '
        'provider: ${providerId.value}, '
        'accountId: $accountId, '
        'itemId: $itemId, '
        'query: $query, '
        'limit: $limit, '
        'actionType: ${actionType?.jsonName}, '
        'draftId: $draftId)';
  }
}

class FakeConnectorAuthenticateRequest {
  const FakeConnectorAuthenticateRequest({
    required this.providerId,
    this.accountId,
  });

  final FakeConnectorProviderId providerId;
  final String? accountId;
}

class FakeConnectorAuthenticationResult {
  const FakeConnectorAuthenticationResult({
    required this.account,
    required this.status,
    required this.sessionEstablishedAt,
  });

  final FakeConnectorAccountFixture account;
  final ConnectorAccountStatus status;
  final DateTime sessionEstablishedAt;

  FakeConnectorProviderId get providerId => account.providerId;
  ConnectorProviderType get providerType => account.providerId.providerType;
  AgentPermissionCategory get permissionCategory => account.permissionCategory;
}

class FakeConnectorMetadataListRequest {
  const FakeConnectorMetadataListRequest({
    required this.providerId,
    this.accountId,
    this.kind,
    this.limit = 100,
  });

  final FakeConnectorProviderId providerId;
  final String? accountId;
  final ConnectorItemKind? kind;
  final int limit;
}

class FakeConnectorMetadataSearchRequest {
  const FakeConnectorMetadataSearchRequest({
    required this.providerId,
    required this.query,
    this.accountId,
    this.kind,
    this.limit = 100,
  });

  final FakeConnectorProviderId providerId;
  final String query;
  final String? accountId;
  final ConnectorItemKind? kind;
  final int limit;
}

class FakeConnectorMetadataItem {
  FakeConnectorMetadataItem._({
    required this.providerId,
    required this.providerType,
    required this.accountId,
    required this.itemId,
    required this.kind,
    required this.title,
    required this.snippet,
    required this.providerCreatedAt,
    required this.providerUpdatedAt,
    required this.metadata,
    required this.permissionCategory,
    this.mimeType,
  });

  factory FakeConnectorMetadataItem.fromFixture(
    FakeConnectorItemFixture fixture,
  ) {
    return FakeConnectorMetadataItem._(
      providerId: fixture.providerId,
      providerType: fixture.providerId.providerType,
      accountId: fixture.accountId,
      itemId: fixture.itemId,
      kind: fixture.kind,
      title: fixture.title,
      snippet: ConnectorSnippet(fixture.snippet),
      mimeType: fixture.mimeType,
      providerCreatedAt: fixture.providerCreatedAt,
      providerUpdatedAt: fixture.providerUpdatedAt,
      metadata: Map.unmodifiable(fixture.metadata),
      permissionCategory: fixture.metadataPermission,
    );
  }

  final FakeConnectorProviderId providerId;
  final ConnectorProviderType providerType;
  final String accountId;
  final String itemId;
  final ConnectorItemKind kind;
  final String title;
  final ConnectorSnippet snippet;
  final String? mimeType;
  final DateTime providerCreatedAt;
  final DateTime providerUpdatedAt;
  final Map<String, String> metadata;
  final AgentPermissionCategory permissionCategory;
}

class FakeConnectorContentFetchRequest {
  const FakeConnectorContentFetchRequest({
    required this.providerId,
    required this.accountId,
    required this.itemId,
    required this.maxChars,
  });

  final FakeConnectorProviderId providerId;
  final String accountId;
  final String itemId;
  final int maxChars;
}

class FakeConnectorContentFetchResult {
  const FakeConnectorContentFetchResult({
    required this.providerId,
    required this.accountId,
    required this.itemId,
    required this.content,
    required this.returnedChars,
    required this.totalChars,
    required this.truncated,
    this.permissionCategory = AgentPermissionCategory.connectorContentRead,
  });

  final FakeConnectorProviderId providerId;
  final String accountId;
  final String itemId;
  final String content;
  final int returnedChars;
  final int totalChars;
  final bool truncated;
  final AgentPermissionCategory permissionCategory;
}

class FakeConnectorExternalActionDraftRequest {
  const FakeConnectorExternalActionDraftRequest({
    required this.providerId,
    required this.accountId,
    required this.actionType,
    required this.targetSummary,
    required this.sanitizedPayloadSummary,
    required this.riskLevel,
    required this.now,
    this.expiresIn = const Duration(minutes: 15),
  });

  final FakeConnectorProviderId providerId;
  final String accountId;
  final AgentExternalActionType actionType;
  final String targetSummary;
  final String sanitizedPayloadSummary;
  final AgentExternalActionRiskLevel riskLevel;
  final DateTime now;
  final Duration expiresIn;
}

class FakeConnectorExternalActionDraftResult {
  const FakeConnectorExternalActionDraftResult({
    required this.draft,
    this.permissionCategory = AgentPermissionCategory.connectorExternalWrite,
    this.status = 'drafted',
  });

  final AgentExternalActionDraft draft;
  final AgentPermissionCategory permissionCategory;
  final String status;
}

class FakeConnectorExternalActionExecutionRequest {
  const FakeConnectorExternalActionExecutionRequest({
    required this.providerId,
    required this.draftId,
    required this.confirmationToken,
    required this.actionType,
    required this.now,
    this.accountId,
  });

  final FakeConnectorProviderId providerId;
  final String? accountId;
  final String draftId;
  final String confirmationToken;
  final AgentExternalActionType actionType;
  final DateTime now;
}

class FakeConnectorExternalActionExecutionResult {
  const FakeConnectorExternalActionExecutionResult({
    required this.guardResult,
    required this.status,
    this.draft,
    this.permissionCategory = AgentPermissionCategory.connectorExternalWrite,
  });

  final AgentExternalActionDraftGuardResult guardResult;
  final String status;
  final AgentExternalActionDraft? draft;
  final AgentPermissionCategory permissionCategory;

  bool get executed => status == 'executed';
}

class InMemoryFakeConnectorProviderClient
    implements FakeConnectorProviderClient {
  InMemoryFakeConnectorProviderClient({
    Iterable<FakeConnectorAccountFixture>? accounts,
    Iterable<FakeConnectorItemFixture>? items,
    Map<FakeConnectorProviderOperation, Duration> operationLatencies = const {},
    FakeConnectorLatencyHook? latencyHook,
  }) : _accounts = List.unmodifiable(
         accounts ?? FakeConnectorFixtures.accounts,
       ),
       _items = List.unmodifiable(items ?? FakeConnectorFixtures.items),
       _operationLatencies = Map.unmodifiable(operationLatencies),
       _latencyHook = latencyHook ?? _defaultLatencyHook;

  final List<FakeConnectorAccountFixture> _accounts;
  final List<FakeConnectorItemFixture> _items;
  final Map<FakeConnectorProviderOperation, Duration> _operationLatencies;
  final FakeConnectorLatencyHook _latencyHook;
  final _capturedCalls = <FakeConnectorProviderCall>[];
  final _failures = <FakeConnectorProviderOperation, List<Object>>{};
  final _drafts = <String, AgentExternalActionDraft>{};
  var _draftCounter = 0;

  @override
  List<FakeConnectorProviderCall> get capturedCalls =>
      List.unmodifiable(_capturedCalls);

  @override
  void failNext(FakeConnectorProviderOperation operation, {Object? error}) {
    final failures = _failures.putIfAbsent(operation, () => <Object>[]);
    failures.add(
      error ??
          FakeConnectorProviderException(
            operation,
            'forced_${operation.name}_failure',
          ),
    );
  }

  @override
  Future<FakeConnectorAuthenticationResult> authenticate(
    FakeConnectorAuthenticateRequest request,
  ) async {
    _capture(
      FakeConnectorProviderCall(
        operation: FakeConnectorProviderOperation.authenticate,
        providerId: request.providerId,
        accountId: request.accountId,
      ),
    );
    await _runLatencyAndFailure(FakeConnectorProviderOperation.authenticate);
    final account = _accountFor(
      request.providerId,
      accountId: request.accountId,
    );
    return FakeConnectorAuthenticationResult(
      account: account,
      status: ConnectorAccountStatus.connected,
      sessionEstablishedAt: account.authenticatedAt,
    );
  }

  @override
  Future<List<FakeConnectorMetadataItem>> listMetadata(
    FakeConnectorMetadataListRequest request,
  ) async {
    _capture(
      FakeConnectorProviderCall(
        operation: FakeConnectorProviderOperation.listMetadata,
        providerId: request.providerId,
        accountId: request.accountId,
        limit: request.limit,
      ),
    );
    await _runLatencyAndFailure(FakeConnectorProviderOperation.listMetadata);
    return _itemsFor(
          providerId: request.providerId,
          accountId: request.accountId,
          kind: request.kind,
        )
        .take(_safeLimit(request.limit))
        .map(FakeConnectorMetadataItem.fromFixture)
        .toList(growable: false);
  }

  @override
  Future<List<FakeConnectorMetadataItem>> searchMetadata(
    FakeConnectorMetadataSearchRequest request,
  ) async {
    final safeQuery = _safeQueryForCapture(request.query);
    _capture(
      FakeConnectorProviderCall(
        operation: FakeConnectorProviderOperation.searchMetadata,
        providerId: request.providerId,
        accountId: request.accountId,
        query: safeQuery.isEmpty ? null : safeQuery,
        limit: request.limit,
      ),
    );
    await _runLatencyAndFailure(FakeConnectorProviderOperation.searchMetadata);
    if (safeQuery.isEmpty) {
      return listMetadata(
        FakeConnectorMetadataListRequest(
          providerId: request.providerId,
          accountId: request.accountId,
          kind: request.kind,
          limit: request.limit,
        ),
      );
    }
    final normalizedQuery = safeQuery.toLowerCase();
    return _itemsFor(
          providerId: request.providerId,
          accountId: request.accountId,
          kind: request.kind,
        )
        .where((item) => _matchesQuery(item, normalizedQuery))
        .take(_safeLimit(request.limit))
        .map(FakeConnectorMetadataItem.fromFixture)
        .toList(growable: false);
  }

  @override
  Future<FakeConnectorContentFetchResult> fetchContent(
    FakeConnectorContentFetchRequest request,
  ) async {
    _capture(
      FakeConnectorProviderCall(
        operation: FakeConnectorProviderOperation.fetchContent,
        providerId: request.providerId,
        accountId: request.accountId,
        itemId: request.itemId,
        limit: request.maxChars,
      ),
    );
    await _runLatencyAndFailure(FakeConnectorProviderOperation.fetchContent);
    final item = _itemFor(
      providerId: request.providerId,
      accountId: request.accountId,
      itemId: request.itemId,
    );
    final maxChars = _safeMaxChars(request.maxChars);
    final totalChars = item.fullContent.length;
    final content = item.fullContent.substring(
      0,
      maxChars < totalChars ? maxChars : totalChars,
    );
    return FakeConnectorContentFetchResult(
      providerId: item.providerId,
      accountId: item.accountId,
      itemId: item.itemId,
      content: content,
      returnedChars: content.length,
      totalChars: totalChars,
      truncated: content.length < totalChars,
      permissionCategory: item.contentPermission,
    );
  }

  @override
  Future<FakeConnectorExternalActionDraftResult> draftExternalAction(
    FakeConnectorExternalActionDraftRequest request,
  ) async {
    _capture(
      FakeConnectorProviderCall(
        operation: FakeConnectorProviderOperation.draftExternalAction,
        providerId: request.providerId,
        accountId: request.accountId,
        actionType: request.actionType,
      ),
    );
    await _runLatencyAndFailure(
      FakeConnectorProviderOperation.draftExternalAction,
    );
    _accountFor(request.providerId, accountId: request.accountId);
    final draftNumber = (++_draftCounter).toString().padLeft(4, '0');
    final draft = AgentExternalActionDraft.create(
      id: 'draft-${request.providerId.value}-$draftNumber',
      confirmationToken: 'confirmation-fixture-$draftNumber',
      provider: request.providerId.value,
      actionType: request.actionType,
      targetSummary: request.targetSummary,
      riskLevel: request.riskLevel,
      sanitizedPayloadSummary: request.sanitizedPayloadSummary,
      createdAt: request.now,
      expiresAt: request.now.add(request.expiresIn),
    );
    _drafts[draft.id] = draft;
    return FakeConnectorExternalActionDraftResult(draft: draft);
  }

  @override
  Future<FakeConnectorExternalActionExecutionResult> executeExternalAction(
    FakeConnectorExternalActionExecutionRequest request,
  ) async {
    final safeDraftId = sanitizeAgentExternalActionIdentifier(request.draftId);
    _capture(
      FakeConnectorProviderCall(
        operation: FakeConnectorProviderOperation.executeExternalAction,
        providerId: request.providerId,
        accountId: request.accountId,
        actionType: request.actionType,
        draftId: safeDraftId,
      ),
    );
    await _runLatencyAndFailure(
      FakeConnectorProviderOperation.executeExternalAction,
    );
    final draft = _drafts[safeDraftId];
    final guardResult = AgentExternalActionDraftGuardResult.evaluate(
      draft: draft,
      confirmationToken: request.confirmationToken,
      provider: request.providerId.value,
      actionType: request.actionType,
      now: request.now,
    );
    final effectiveDraft = guardResult.draft;
    if (!guardResult.allowed) {
      if (effectiveDraft != null) {
        _drafts[effectiveDraft.id] = effectiveDraft;
      }
      return FakeConnectorExternalActionExecutionResult(
        guardResult: guardResult,
        status: guardResult.status.name,
        draft: effectiveDraft,
      );
    }

    final executedDraft = effectiveDraft!.copyWith(
      status: AgentExternalActionDraftStatus.executed,
      executedAt: request.now,
    );
    _drafts[executedDraft.id] = executedDraft;
    return FakeConnectorExternalActionExecutionResult(
      guardResult: guardResult,
      status: 'executed',
      draft: executedDraft,
    );
  }

  AgentExternalActionDraft confirmDraft(String draftId, {DateTime? decidedAt}) {
    final safeDraftId = sanitizeAgentExternalActionIdentifier(draftId);
    final draft = _drafts[safeDraftId];
    if (draft == null) {
      throw ArgumentError('Unknown fake connector draft');
    }
    final confirmed = draft.copyWith(
      status: AgentExternalActionDraftStatus.confirmed,
      decidedAt: decidedAt ?? draft.createdAt.add(const Duration(minutes: 1)),
    );
    _drafts[confirmed.id] = confirmed;
    return confirmed;
  }

  void _capture(FakeConnectorProviderCall call) {
    _capturedCalls.add(call);
  }

  Future<void> _runLatencyAndFailure(
    FakeConnectorProviderOperation operation,
  ) async {
    final delay = _operationLatencies[operation] ?? Duration.zero;
    if (delay > Duration.zero) {
      await _latencyHook(operation, delay);
    }
    final failures = _failures[operation];
    if (failures != null && failures.isNotEmpty) {
      throw failures.removeAt(0);
    }
  }

  FakeConnectorAccountFixture _accountFor(
    FakeConnectorProviderId providerId, {
    String? accountId,
  }) {
    for (final account in _accounts) {
      if (account.providerId != providerId) continue;
      if (accountId != null && account.accountId != accountId) continue;
      return account;
    }
    throw ArgumentError('Unknown fake connector account');
  }

  FakeConnectorItemFixture _itemFor({
    required FakeConnectorProviderId providerId,
    required String accountId,
    required String itemId,
  }) {
    for (final item in _items) {
      if (item.providerId != providerId) continue;
      if (item.accountId != accountId) continue;
      if (item.itemId != itemId) continue;
      return item;
    }
    throw ArgumentError('Unknown fake connector item');
  }

  Iterable<FakeConnectorItemFixture> _itemsFor({
    required FakeConnectorProviderId providerId,
    String? accountId,
    ConnectorItemKind? kind,
  }) sync* {
    for (final item in _items) {
      if (item.providerId != providerId) continue;
      if (accountId != null && item.accountId != accountId) continue;
      if (kind != null && item.kind != kind) continue;
      yield item;
    }
  }

  static bool _matchesQuery(
    FakeConnectorItemFixture item,
    String normalizedQuery,
  ) {
    for (final field in item.searchableMetadataFields) {
      if (field.toLowerCase().contains(normalizedQuery)) return true;
    }
    return false;
  }
}

FutureOr<void> _defaultLatencyHook(
  FakeConnectorProviderOperation operation,
  Duration requestedDelay,
) {}

int _safeLimit(int limit) {
  if (limit < 0) return 0;
  if (limit > 500) return 500;
  return limit;
}

int _safeMaxChars(int maxChars) {
  if (maxChars < 0) return 0;
  if (maxChars > 4000) return 4000;
  return maxChars;
}

String _safeQueryForCapture(String value) {
  final normalized = _normalizeText(value);
  if (normalized.isEmpty) return '';
  if (_isUnsafeForCapture(normalized)) return '[redacted-query]';
  return normalized.length > 80 ? normalized.substring(0, 80) : normalized;
}

String _normalizeText(String value) {
  return value
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

bool _isUnsafeForCapture(String value) {
  final lower = value.toLowerCase();
  if (lower.contains('bearer ') ||
      lower.startsWith('ya29.') ||
      lower.contains('access_token') ||
      lower.contains('refresh_token') ||
      lower.contains('oauth_token') ||
      lower.contains('authorization=')) {
    return true;
  }
  if (RegExp(
    r'\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b',
    caseSensitive: false,
  ).hasMatch(value)) {
    return true;
  }
  if (RegExp(r'https?://\S+\?\S+', caseSensitive: false).hasMatch(value)) {
    return true;
  }
  return RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  ).hasMatch(value);
}
