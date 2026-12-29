// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;

import '../../domain/google_connector_scope_registry.dart';
import '../sync/connector_metadata_sync_models.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';
import 'google_connector_error_mapper.dart';
import 'google_connector_gmail_metadata_mapper.dart';

final googleGmailSearchClientProvider = Provider<GoogleGmailSearchClient>((
  ref,
) {
  return GoogleGmailSearchClient(
    ref.watch(googleConnectorClientFactoryProvider),
  );
});

class GoogleGmailSearchClient {
  GoogleGmailSearchClient(this._clientFactory);

  static const _userId = 'me';
  static const _threadListFields =
      'threads(id),nextPageToken,resultSizeEstimate';
  static const _threadFields =
      'id,historyId,snippet,messages(id,threadId,historyId,internalDate,'
      'labelIds,snippet,sizeEstimate,payload/headers)';

  final GoogleConnectorClientFactory _clientFactory;

  Future<GoogleGmailSearchResult> search(GoogleGmailSearchRequest request) {
    return _mapGoogleSearchErrors(() async {
      final query = normalizeGmailSearchQuery(request.query);
      if (query == null) {
        throw const ConnectorMetadataSyncException(
          ConnectorMetadataSyncErrorType.validation,
        );
      }
      final labels = _safeGmailLabelIds(request.labelIds);
      if (labels == null) {
        throw const ConnectorMetadataSyncException(
          ConnectorMetadataSyncErrorType.validation,
        );
      }

      GoogleConnectorAuthorizedApi<google_gmail.GmailApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _clientFactory.gmailApi(
          operations: const [GoogleConnectorOperation.gmailContentRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: request.account.providerAccountIdHash,
          knownGrantedScopes: request.account.grantedScopes,
        );
        request.cancellationToken.throwIfCancelled();

        final response = await authorized.api.users.threads.list(
          _userId,
          maxResults: _boundedSearchPageSize(request.maxResults),
          labelIds: labels.isEmpty ? null : labels,
          includeSpamTrash: false,
          q: _providerQuery(
            query: query,
            startDate: request.startDate,
            endDate: request.endDate,
          ),
          $fields: _threadListFields,
        );
        request.cancellationToken.throwIfCancelled();

        final items = <ConnectorMetadataSyncItem>[];
        for (final listed
            in response.threads ?? const <google_gmail.Thread>[]) {
          request.cancellationToken.throwIfCancelled();
          final threadId = listed.id;
          if (threadId == null || threadId.isEmpty) continue;
          final thread = await authorized.api.users.threads.get(
            _userId,
            threadId,
            format: 'metadata',
            metadataHeaders: googleGmailMetadataHeaders,
            $fields: _threadFields,
          );
          final item = googleGmailThreadSyncItem(
            thread,
            fallbackThreadId: threadId,
          );
          if (item != null) items.add(item);
        }

        return GoogleGmailSearchResult(
          items: List.unmodifiable(items),
          hasMore: response.nextPageToken?.trim().isNotEmpty == true,
        );
      } finally {
        authorized?.close();
      }
    });
  }
}

class GoogleGmailSearchRequest {
  const GoogleGmailSearchRequest({
    required this.account,
    required this.query,
    required this.maxResults,
    required this.cancellationToken,
    this.startDate,
    this.endDate,
    this.labelIds = const {},
  });

  final ConnectorMetadataSyncAccount account;
  final String query;
  final DateTime? startDate;
  final DateTime? endDate;
  final Set<String> labelIds;
  final int maxResults;
  final ConnectorMetadataSyncCancellationToken cancellationToken;
}

class GoogleGmailSearchResult {
  const GoogleGmailSearchResult({required this.items, required this.hasMore});

  final List<ConnectorMetadataSyncItem> items;
  final bool hasMore;
}

String? normalizeGmailSearchQuery(Object? raw, {int maxChars = 256}) {
  if (raw is! String) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < raw.length; i++) {
    final code = raw.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x20) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    buffer.writeCharCode(code);
    pendingSpace = false;
  }
  var normalized = buffer.toString().trim();
  if (normalized.isEmpty) return null;
  if (_isBearerLikeSecret(normalized)) return null;
  if (normalized.length > maxChars) {
    normalized = normalized.substring(0, maxChars).trim();
  }
  return normalized.isEmpty ? null : normalized;
}

String _providerQuery({
  required String query,
  required DateTime? startDate,
  required DateTime? endDate,
}) {
  final parts = <String>[query];
  if (startDate != null) {
    parts.add('after:${_gmailQueryDate(startDate)}');
  }
  if (endDate != null) {
    parts.add(
      'before:${_gmailQueryDate(endDate.add(const Duration(days: 1)))}',
    );
  }
  return parts.join(' ');
}

String _gmailQueryDate(DateTime value) {
  final utc = DateTime.utc(value.year, value.month, value.day);
  return '${utc.year.toString().padLeft(4, '0')}/'
      '${utc.month.toString().padLeft(2, '0')}/'
      '${utc.day.toString().padLeft(2, '0')}';
}

int _boundedSearchPageSize(int value) {
  if (value < 1) return 1;
  if (value > 51) return 51;
  return value;
}

List<String>? _safeGmailLabelIds(Set<String> raw) {
  if (raw.length > 20) return null;
  final labels = <String>[];
  for (final item in raw) {
    final value = item.trim();
    if (value.isEmpty) continue;
    if (value.length > 64) return null;
    for (var i = 0; i < value.length; i++) {
      final code = value.codeUnitAt(i);
      final isDigit = code >= 0x30 && code <= 0x39;
      final isUpper = code >= 0x41 && code <= 0x5A;
      final isLower = code >= 0x61 && code <= 0x7A;
      final isSafePunctuation = code == 0x2D || code == 0x5F;
      if (!isDigit && !isUpper && !isLower && !isSafePunctuation) {
        return null;
      }
    }
    labels.add(value);
  }
  labels.sort();
  return List.unmodifiable(labels);
}

Future<T> _mapGoogleSearchErrors<T>(Future<T> Function() action) {
  return guardGoogleApiErrors(action);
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
