// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../domain/drive_write_eligibility.dart';
import '../../domain/models/connector_models.dart';
import '../repositories/connector_metadata_repository.dart';
import 'connector_metadata_sync_models.dart';

final connectorMetadataItemUpserterProvider =
    Provider<ConnectorMetadataItemUpserter>((ref) {
      return ConnectorMetadataItemUpserter(
        metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
      );
    });

class ConnectorMetadataItemUpserter {
  ConnectorMetadataItemUpserter({
    required ConnectorMetadataRepository metadataRepository,
    DateTime Function()? now,
  }) : _metadataRepository = metadataRepository,
       _now = now ?? DateTime.now;

  final ConnectorMetadataRepository _metadataRepository;
  final DateTime Function() _now;

  Future<ConnectorItem> upsert({
    required ConnectorAccount account,
    required ConnectorProviderType provider,
    required ConnectorMetadataSyncItem item,
    DateTime? observedAt,
  }) async {
    final providerItemIdHash = _hashProviderValue(
      provider: provider,
      kind: item.kind,
      scope: 'item',
      value: item.providerItemId,
    );
    final safeSnippet = _safeText(
      item.snippet,
      maxChars: ConnectorMetadataRepository.maxSnippetChars,
      maxBytes: ConnectorMetadataRepository.maxSnippetBytes,
    );
    final existing = await _metadataRepository.getItemByProviderHash(
      accountId: account.id,
      itemType: item.kind.storageValue,
      providerItemIdHash: providerItemIdHash,
      includeDeleted: true,
    );
    final providerMetadata = _metadataWithSnippetFreshness(
      item.metadata,
      snippet: safeSnippet,
      providerUpdatedAt: item.providerUpdatedAt,
      refreshedAt: _now(),
    );
    return _metadataRepository.upsertItem(
      accountId: account.id,
      provider: provider.storageValue,
      itemType: item.kind.storageValue,
      providerItemIdHash: providerItemIdHash,
      providerItemId: item.providerItemId,
      parentProviderItemId: _safeText(item.parentProviderItemId, maxChars: 512),
      parentProviderItemIdHash: _hashOptionalProviderValue(
        provider: provider,
        kind: item.kind,
        scope: 'parent',
        value: item.parentProviderItemId,
      ),
      threadProviderItemId: _safeText(item.threadProviderItemId, maxChars: 512),
      threadProviderItemIdHash: _hashOptionalProviderValue(
        provider: provider,
        kind: item.kind,
        scope: 'thread',
        value: item.threadProviderItemId,
      ),
      title: _safeText(item.title, maxChars: 512),
      mimeType: _safeText(item.mimeType, maxChars: 127),
      providerCreatedAt: item.providerCreatedAt,
      providerUpdatedAt: item.providerUpdatedAt,
      lastSeenAt: observedAt,
      snippet: safeSnippet,
      stableHash: _hashOptionalProviderValue(
        provider: provider,
        kind: item.kind,
        scope: 'stable',
        value: item.stableHashSource,
      ),
      versionToken: _safeText(item.versionToken, maxChars: 512),
      isDeleted: item.isDeleted,
      deletedAt: item.deletedAt,
      metadata: preserveDriveWriteEligibilityMetadata(
        providerMetadata: providerMetadata,
        existingMetadata: _decodeMetadata(existing?.metadata),
      ),
    );
  }
}

String _hashProviderValue({
  required ConnectorProviderType provider,
  required ConnectorItemKind kind,
  required String scope,
  required String value,
}) {
  return sha256
      .convert(
        utf8.encode(
          'connector_metadata_v1:${provider.storageValue}:'
          '${kind.storageValue}:$scope:$value',
        ),
      )
      .toString();
}

String? _hashOptionalProviderValue({
  required ConnectorProviderType provider,
  required ConnectorItemKind kind,
  required String scope,
  required String? value,
}) {
  final normalized = _safeText(value, maxChars: 512);
  if (normalized == null) return null;
  return _hashProviderValue(
    provider: provider,
    kind: kind,
    scope: scope,
    value: normalized,
  );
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

Map<String, dynamic>? _safeMetadata(Map<String, dynamic>? metadata) {
  if (metadata == null || metadata.isEmpty) return null;
  final safe = <String, dynamic>{};
  for (final entry in metadata.entries) {
    final key = _safeMetadataKey(entry.key);
    if (key == null) continue;
    final value = _safeMetadataValue(entry.value);
    if (value != null) safe[key] = value;
  }
  return safe.isEmpty ? null : safe;
}

Map<String, dynamic>? _decodeMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return null;
  try {
    final decoded = jsonDecode(encoded);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
  } on FormatException {
    return null;
  }
  return null;
}

Map<String, dynamic>? _metadataWithSnippetFreshness(
  Map<String, dynamic>? metadata, {
  required String? snippet,
  required DateTime? providerUpdatedAt,
  required DateTime refreshedAt,
}) {
  final safe = <String, dynamic>{...?_safeMetadata(metadata)};
  if (snippet == null) {
    safe.remove(ConnectorSnippetMetadataKeys.source);
    safe.remove(ConnectorSnippetMetadataKeys.refreshedAt);
    safe.remove(ConnectorSnippetMetadataKeys.providerUpdatedAt);
    return safe.isEmpty ? null : safe;
  }

  final rawSource = safe[ConnectorSnippetMetadataKeys.source];
  final source =
      rawSource is String && ConnectorSnippetSources.allowed.contains(rawSource)
      ? rawSource
      : ConnectorSnippetSources.providerMetadata;
  safe[ConnectorSnippetMetadataKeys.source] = source;
  safe[ConnectorSnippetMetadataKeys.refreshedAt] = refreshedAt
      .toUtc()
      .toIso8601String();
  if (providerUpdatedAt != null) {
    safe[ConnectorSnippetMetadataKeys.providerUpdatedAt] = providerUpdatedAt
        .toUtc()
        .toIso8601String();
  } else {
    safe.remove(ConnectorSnippetMetadataKeys.providerUpdatedAt);
  }
  return safe;
}

String? _safeMetadataKey(String value) {
  final normalized = _normalizeText(value);
  if (normalized == null || normalized.length > 64) return null;
  final lower = normalized.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  for (final fragment in const [
    'authorization',
    'body',
    'content',
    'cookie',
    'credential',
    'password',
    'prompt',
    'secret',
    'token',
  ]) {
    if (lower.contains(fragment)) return null;
  }
  return normalized;
}

Object? _safeMetadataValue(Object? value) {
  if (value == null || value is bool || value is num) return value;
  if (value is String) return _safeText(value, maxChars: 256);
  if (value is Iterable) {
    final safeList = value
        .map(_safeMetadataValue)
        .where((item) => item != null)
        .toList(growable: false);
    return safeList.isEmpty ? null : safeList;
  }
  return null;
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
