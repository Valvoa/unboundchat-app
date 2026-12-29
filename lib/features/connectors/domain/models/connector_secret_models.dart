// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'connector_models.dart';

enum ConnectorSecretKind {
  oauthAccessToken,
  oauthRefreshToken,
  oauthIdToken,
  session,
  cursorToken,
  providerState;

  static ConnectorSecretKind fromStorageValue(String value) {
    switch (value.trim().toLowerCase()) {
      case 'oauth_access_token':
        return ConnectorSecretKind.oauthAccessToken;
      case 'oauth_refresh_token':
        return ConnectorSecretKind.oauthRefreshToken;
      case 'oauth_id_token':
        return ConnectorSecretKind.oauthIdToken;
      case 'session':
        return ConnectorSecretKind.session;
      case 'cursor_token':
        return ConnectorSecretKind.cursorToken;
      case 'provider_state':
        return ConnectorSecretKind.providerState;
      default:
        throw ArgumentError('Invalid connector secret kind');
    }
  }

  String get storageValue {
    return switch (this) {
      ConnectorSecretKind.oauthAccessToken => 'oauth_access_token',
      ConnectorSecretKind.oauthRefreshToken => 'oauth_refresh_token',
      ConnectorSecretKind.oauthIdToken => 'oauth_id_token',
      ConnectorSecretKind.session => 'session',
      ConnectorSecretKind.cursorToken => 'cursor_token',
      ConnectorSecretKind.providerState => 'provider_state',
    };
  }
}

class ConnectorSecretAccountRef {
  factory ConnectorSecretAccountRef({
    required ConnectorProviderType provider,
    required String accountUuid,
  }) {
    final safeProvider = _normalizeProvider(provider);
    final safeAccountUuid = _normalizeSegment(
      accountUuid,
      'accountUuid',
      maxChars: 64,
    );
    return ConnectorSecretAccountRef._(
      provider: safeProvider,
      accountUuid: safeAccountUuid,
    );
  }

  const ConnectorSecretAccountRef._({
    required this.provider,
    required this.accountUuid,
  });

  static const storageKeyPrefix = 'uc_connector_secret_v1';
  static const indexKeyPrefix = 'uc_connector_secret_index_v1';

  final ConnectorProviderType provider;
  final String accountUuid;

  String get accountStorageKeyPrefix {
    return '${storageKeyPrefix}_${provider.storageValue}_$accountUuid';
  }

  String get indexKey {
    return '${indexKeyPrefix}_${provider.storageValue}_$accountUuid';
  }

  bool containsStorageKey(String key) {
    return key.startsWith('${accountStorageKeyPrefix}_');
  }
}

class ConnectorSecretRef {
  factory ConnectorSecretRef.forScopes({
    required ConnectorProviderType provider,
    required String accountUuid,
    required ConnectorSecretKind kind,
    Iterable<String> scopeNames = const [],
  }) {
    final account = ConnectorSecretAccountRef(
      provider: provider,
      accountUuid: accountUuid,
    );
    return ConnectorSecretRef._(
      account: account,
      kind: kind,
      scopeHash: _hashScopes(scopeNames),
    );
  }

  factory ConnectorSecretRef.cursorToken({
    required ConnectorProviderType provider,
    required String accountUuid,
    required ConnectorItemKind itemKind,
    required String cursorKind,
  }) {
    return ConnectorSecretRef.forScopes(
      provider: provider,
      accountUuid: accountUuid,
      kind: ConnectorSecretKind.cursorToken,
      scopeNames: ['cursor', itemKind.storageValue, cursorKind],
    );
  }

  factory ConnectorSecretRef.fromPointer(String pointer) {
    final uri = Uri.tryParse(pointer.trim());
    if (uri == null ||
        uri.scheme != 'secure-storage' ||
        uri.host != 'connectors') {
      throw ArgumentError('Invalid connector secret pointer');
    }

    final segments = uri.pathSegments;
    if (segments.length != 5 || segments[0] != 'v1') {
      throw ArgumentError('Invalid connector secret pointer');
    }

    final provider = ConnectorProviderType.fromStorageValue(segments[1]);
    final account = ConnectorSecretAccountRef(
      provider: provider,
      accountUuid: segments[2],
    );
    final kind = ConnectorSecretKind.fromStorageValue(segments[3]);
    final scopeHash = _normalizeScopeHash(segments[4]);
    return ConnectorSecretRef._(
      account: account,
      kind: kind,
      scopeHash: scopeHash,
    );
  }

  const ConnectorSecretRef._({
    required this.account,
    required this.kind,
    required this.scopeHash,
  });

  static const pointerPrefix = 'secure-storage://connectors/v1/';

  final ConnectorSecretAccountRef account;
  final ConnectorSecretKind kind;
  final String scopeHash;

  ConnectorProviderType get provider => account.provider;
  String get accountUuid => account.accountUuid;

  String get storageKey {
    return '${account.accountStorageKeyPrefix}_${kind.storageValue}_sh_$scopeHash';
  }

  String get pointer {
    return '$pointerPrefix${provider.storageValue}/$accountUuid/'
        '${kind.storageValue}/$scopeHash';
  }

  static bool isConnectorPointer(String? value) {
    return value != null && value.startsWith(pointerPrefix);
  }

  static ConnectorSecretRef? tryParsePointer(String? pointer) {
    if (pointer == null) return null;
    try {
      return ConnectorSecretRef.fromPointer(pointer);
    } on ArgumentError {
      return null;
    }
  }
}

ConnectorProviderType _normalizeProvider(ConnectorProviderType provider) {
  if (provider == ConnectorProviderType.unknown) {
    throw ArgumentError('Invalid connector provider');
  }
  return provider;
}

String _normalizeSegment(String value, String field, {required int maxChars}) {
  final normalized = value.trim().toLowerCase();
  if (normalized.isEmpty || normalized.length > maxChars) {
    throw ArgumentError('Invalid $field');
  }
  for (var i = 0; i < normalized.length; i++) {
    final code = normalized.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isLower = code >= 0x61 && code <= 0x7A;
    final isSafePunctuation = code == 0x2D || code == 0x5F;
    if (!isDigit && !isLower && !isSafePunctuation) {
      throw ArgumentError('Invalid $field');
    }
  }
  return normalized;
}

String _normalizeScopeHash(String value) {
  final normalized = value.trim().toLowerCase();
  if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(normalized)) {
    throw ArgumentError('Invalid connector secret scope hash');
  }
  return normalized;
}

String _hashScopes(Iterable<String> scopes) {
  final normalizedScopes = <String>{};
  for (final scope in scopes) {
    final normalized = _normalizeScopeName(scope);
    if (normalized != null) normalizedScopes.add(normalized);
  }
  final sortedScopes = normalizedScopes.toList()..sort();
  return sha256.convert(utf8.encode(jsonEncode(sortedScopes))).toString();
}

String? _normalizeScopeName(String value) {
  final normalized = value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  if (normalized.isEmpty) return null;
  if (normalized.length > 512 || _hasControlChars(normalized)) {
    throw ArgumentError('Invalid connector secret scope');
  }
  if (_containsEmail(normalized) ||
      _containsUrlWithQuery(normalized) ||
      _isBearerLikeSecret(normalized)) {
    throw ArgumentError('Unsafe connector secret scope');
  }
  return normalized;
}

bool _hasControlChars(String value) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return true;
  }
  return false;
}

bool _containsEmail(String value) {
  return RegExp(r'\S+@\S+').hasMatch(value);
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
