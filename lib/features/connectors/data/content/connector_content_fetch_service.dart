// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../domain/models/connector_models.dart';
import '../google/google_connector_content_clients.dart';
import '../repositories/connector_metadata_repository.dart';
import 'connector_content_fetch_models.dart';

final connectorContentFetchServiceProvider =
    Provider<ConnectorContentFetchService>((ref) {
      return ConnectorContentFetchService(
        metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
        clients: [
          ref.watch(googleGmailContentClientProvider),
          ref.watch(googleDriveContentClientProvider),
          ref.watch(googleCalendarContentClientProvider),
          ref.watch(googleContactsContentClientProvider),
        ],
      );
    });

class ConnectorContentFetchService {
  ConnectorContentFetchService({
    required ConnectorMetadataRepository metadataRepository,
    required Iterable<ConnectorContentProviderClient> clients,
  }) : _metadataRepository = metadataRepository,
       _clients = {
         for (final client in clients)
           if (client.provider != ConnectorProviderType.unknown)
             client.provider: client,
       };

  final ConnectorMetadataRepository _metadataRepository;
  final Map<ConnectorProviderType, ConnectorContentProviderClient> _clients;

  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentFetchRequest request,
  ) async {
    final token = ConnectorContentFetchCancellationToken(request.isCancelled);
    token.throwIfCancelled();
    if (!request.connectorContentReadGranted) {
      throw const ConnectorContentFetchException(
        ConnectorContentFetchErrorType.permissionNotConfirmed,
      );
    }
    if (request.accountId <= 0 || !_isSafeLocalIdentifier(request.itemUuid)) {
      throw const ConnectorContentFetchException(
        ConnectorContentFetchErrorType.invalidRequest,
      );
    }

    String? resolvedProvider;
    try {
      final account = await _loadConnectedAccount(request.accountId);
      token.throwIfCancelled();
      resolvedProvider = account.provider;
      final provider = ConnectorProviderType.fromStorageValue(account.provider);
      final client = _clients[provider];
      if (client == null) {
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.unsupportedProvider,
        );
      }

      final item = await _metadataRepository.getItem(
        accountId: request.accountId,
        itemUuid: request.itemUuid,
      );
      token.throwIfCancelled();
      if (item == null) {
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.itemNotFound,
        );
      }

      final itemProvider = ConnectorProviderType.fromStorageValue(
        item.provider,
      );
      final itemKind = ConnectorItemKind.fromStorageValue(item.itemType);
      if (itemProvider != provider) {
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.invalidRequest,
        );
      }
      if (!client.supportedItemKinds.contains(itemKind)) {
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.unsupportedItemKind,
        );
      }
      final providerItemId = item.providerItemId?.trim();
      if (providerItemId == null || providerItemId.isEmpty) {
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.missingProviderHandle,
        );
      }
      if (!_isAllowedMime(provider, itemKind, item.mimeType)) {
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.unsupportedMimeType,
        );
      }

      final limits = _limitsFor(
        provider,
        itemKind,
        item.mimeType,
        mode: request.mode,
      );
      final maxChars = _boundedInt(
        request.maxChars,
        fallback: limits.defaultMaxChars,
        min: 1,
        max: limits.maxChars,
      );
      final maxBytes = _boundedInt(
        request.maxBytes,
        fallback: limits.defaultMaxBytes,
        min: 1,
        max: limits.maxBytes,
      );

      final result = await client.fetchContent(
        ConnectorContentProviderRequest(
          accountId: account.id,
          accountUuid: account.accountUuid,
          providerAccountIdHash: account.providerAccountIdHash,
          provider: provider,
          itemKind: itemKind,
          providerItemId: providerItemId,
          parentProviderItemId: item.parentProviderItemId,
          threadProviderItemId: item.threadProviderItemId,
          title: item.title,
          mimeType: item.mimeType,
          grantedScopes: decodeConnectorScopes(account.grantedScopesJson),
          mode: request.mode,
          maxChars: maxChars,
          maxBytes: maxBytes,
          cancellationToken: token,
        ),
      );
      token.throwIfCancelled();
      return _enforceLimits(result, maxChars: maxChars, maxBytes: maxBytes);
    } on ConnectorContentFetchException catch (error) {
      if (error.provider == null && resolvedProvider != null) {
        throw ConnectorContentFetchException.withProvider(
          error.type,
          safeMessage: error.safeMessage,
          provider: resolvedProvider,
        );
      }
      rethrow;
    } on ArgumentError {
      throw const ConnectorContentFetchException(
        ConnectorContentFetchErrorType.invalidRequest,
      );
    } catch (_) {
      throw const ConnectorContentFetchException(
        ConnectorContentFetchErrorType.providerError,
      );
    }
  }

  Future<ConnectorAccount> _loadConnectedAccount(int accountId) async {
    final account = await _metadataRepository.getAccount(
      accountId,
      includeDisconnected: true,
    );
    if (account == null) {
      throw const ConnectorContentFetchException(
        ConnectorContentFetchErrorType.accountNotFound,
      );
    }
    if (account.disconnectedAt != null) {
      throw ConnectorContentFetchException.withProvider(
        ConnectorContentFetchErrorType.accountDisconnected,
        provider: account.provider,
      );
    }
    if (account.status != ConnectorAccountStatuses.connected) {
      throw ConnectorContentFetchException.withProvider(
        ConnectorContentFetchErrorType.notConnected,
        provider: account.provider,
      );
    }
    return account;
  }
}

ConnectorContentFetchResult _enforceLimits(
  ConnectorContentFetchResult result, {
  required int maxChars,
  required int maxBytes,
}) {
  if (result is ConnectorTextContentResult) {
    final clipped = _clipString(result.text, maxChars);
    return ConnectorTextContentResult(
      provider: result.provider,
      itemKind: result.itemKind,
      text: clipped.value,
      mimeType: result.mimeType,
      byteCount: clipped.byteCount,
      returnedChars: clipped.value.length,
      totalChars: result.totalChars > result.text.length
          ? result.totalChars
          : result.text.length,
      truncated: result.truncated || clipped.truncated,
    );
  }
  if (result is ConnectorMailThreadContentResult) {
    final clipped = _clipString(result.body, maxChars);
    return ConnectorMailThreadContentResult(
      provider: result.provider,
      itemKind: result.itemKind,
      body: clipped.value,
      messageCount: result.messageCount,
      attachments: result.attachments,
      attachmentCount: result.attachmentCount,
      mimeType: result.mimeType,
      byteCount: clipped.byteCount,
      returnedChars: clipped.value.length,
      totalChars: result.totalChars > result.body.length
          ? result.totalChars
          : result.body.length,
      truncated: result.truncated || clipped.truncated,
    );
  }
  if (result is ConnectorCalendarDetailsContentResult) {
    final clipped = _clipString(result.details, maxChars);
    return ConnectorCalendarDetailsContentResult(
      provider: result.provider,
      details: clipped.value,
      fieldCount: result.fieldCount,
      mimeType: result.mimeType,
      byteCount: clipped.byteCount,
      returnedChars: clipped.value.length,
      totalChars: result.totalChars > result.details.length
          ? result.totalChars
          : result.details.length,
      truncated: result.truncated || clipped.truncated,
    );
  }
  if (result is ConnectorContactDetailsContentResult) {
    final clipped = _clipString(result.details, maxChars);
    return ConnectorContactDetailsContentResult(
      provider: result.provider,
      details: clipped.value,
      fieldCount: result.fieldCount,
      mimeType: result.mimeType,
      byteCount: clipped.byteCount,
      returnedChars: clipped.value.length,
      totalChars: result.totalChars > result.details.length
          ? result.totalChars
          : result.details.length,
      truncated: result.truncated || clipped.truncated,
    );
  }
  if (result is ConnectorBinaryFileContentResult) {
    final clipped = result.bytes.length > maxBytes
        ? Uint8List.fromList(result.bytes.take(maxBytes).toList())
        : result.bytes;
    return ConnectorBinaryFileContentResult(
      provider: result.provider,
      itemKind: result.itemKind,
      bytes: clipped,
      mimeType: result.mimeType,
      fileName: result.fileName,
      byteCount: clipped.length,
      totalBytes: result.totalBytes > result.bytes.length
          ? result.totalBytes
          : result.bytes.length,
      truncated: result.truncated || clipped.length < result.bytes.length,
    );
  }
  return result;
}

bool _isAllowedMime(
  ConnectorProviderType provider,
  ConnectorItemKind kind,
  String? rawMime,
) {
  final mime = rawMime?.trim().toLowerCase();
  return switch (provider) {
    ConnectorProviderType.gmail =>
      (kind == ConnectorItemKind.message || kind == ConnectorItemKind.thread) &&
          (mime == null ||
              mime == 'message/rfc822' ||
              mime == 'application/vnd.google.gmail.thread' ||
              mime == 'text/plain' ||
              mime == 'text/html'),
    ConnectorProviderType.googleDrive =>
      (kind == ConnectorItemKind.file || kind == ConnectorItemKind.document) &&
          mime != null &&
          (_driveTextMimeTypes.contains(mime) ||
              _driveBinaryMimeTypes.contains(mime) ||
              _googleWorkspaceExportMimeTypes.contains(mime)),
    ConnectorProviderType.googleCalendar =>
      kind == ConnectorItemKind.event &&
          (mime == null || mime == 'text/calendar'),
    ConnectorProviderType.googleContacts =>
      kind == ConnectorItemKind.contact &&
          (mime == null ||
              mime == 'text/vcard' ||
              mime == 'application/vnd.google.people.contact'),
    ConnectorProviderType.unknown => false,
  };
}

/// Whether a connector item's MIME type can be fetched or imported by the
/// agent. Exposed so metadata/search callers can fail fast (flag an item as
/// non-importable up front) instead of attempting a fetch that
/// [_isAllowedMime] would reject only after a full round-trip.
class ConnectorMimeSupport {
  const ConnectorMimeSupport({
    required this.fetchable,
    required this.importable,
    required this.exportViaGoogle,
    this.unsupportedReason,
  });

  final bool fetchable;
  final bool importable;

  /// True for Google-native docs that are read via Drive `files.export`.
  final bool exportViaGoogle;

  /// Short machine token when unsupported (e.g. 'legacy_office',
  /// 'unsupported_type', 'unknown_type'); null when supported.
  final String? unsupportedReason;
}

/// Classifies whether [mimeType] can be fetched/imported for [provider] and
/// [kind]. Delegates to the same [_isAllowedMime] authority the fetch path
/// uses, so search hints and actual fetch behaviour can never diverge.
ConnectorMimeSupport classifyConnectorMimeSupport({
  required ConnectorProviderType provider,
  required ConnectorItemKind kind,
  String? mimeType,
}) {
  final allowed = _isAllowedMime(provider, kind, mimeType);
  final mime = mimeType?.trim().toLowerCase();
  final exportViaGoogle =
      provider == ConnectorProviderType.googleDrive &&
      mime != null &&
      _googleWorkspaceExportMimeTypes.contains(mime);
  if (allowed) {
    return ConnectorMimeSupport(
      fetchable: true,
      importable: true,
      exportViaGoogle: exportViaGoogle,
    );
  }
  return ConnectorMimeSupport(
    fetchable: false,
    importable: false,
    exportViaGoogle: false,
    unsupportedReason: _unsupportedMimeReason(mime),
  );
}

String _unsupportedMimeReason(String? mime) {
  if (mime == null || mime.isEmpty) return 'unknown_type';
  const legacyOffice = {
    'application/msword',
    'application/vnd.ms-excel',
    'application/vnd.ms-powerpoint',
    'application/vnd.ms-office',
  };
  if (legacyOffice.contains(mime)) return 'legacy_office';
  return 'unsupported_type';
}

_ConnectorContentLimits _limitsFor(
  ConnectorProviderType provider,
  ConnectorItemKind kind,
  String? rawMime, {
  ConnectorContentFetchMode mode = ConnectorContentFetchMode.preview,
}) {
  final mime = rawMime?.trim().toLowerCase();
  if (provider == ConnectorProviderType.googleDrive &&
      mode == ConnectorContentFetchMode.importFile) {
    return const _ConnectorContentLimits(
      defaultMaxChars: 10 * 1024 * 1024,
      maxChars: 50 * 1024 * 1024,
      defaultMaxBytes: 50 * 1024 * 1024,
      maxBytes: 50 * 1024 * 1024,
    );
  }
  if (provider == ConnectorProviderType.googleDrive &&
      _driveBinaryMimeTypes.contains(mime)) {
    return const _ConnectorContentLimits(
      defaultMaxChars: 1,
      maxChars: 1,
      defaultMaxBytes: 4096,
      maxBytes: 8192,
    );
  }
  return switch (provider) {
    ConnectorProviderType.gmail => const _ConnectorContentLimits(
      defaultMaxChars: 6000,
      maxChars: 6000,
      defaultMaxBytes: 128000,
      maxBytes: 256000,
    ),
    ConnectorProviderType.googleDrive => const _ConnectorContentLimits(
      defaultMaxChars: 6000,
      maxChars: 6000,
      defaultMaxBytes: 128000,
      maxBytes: 256000,
    ),
    ConnectorProviderType.googleCalendar ||
    ConnectorProviderType.googleContacts => const _ConnectorContentLimits(
      defaultMaxChars: 6000,
      maxChars: 6000,
      defaultMaxBytes: 64000,
      maxBytes: 128000,
    ),
    ConnectorProviderType.unknown => const _ConnectorContentLimits(
      defaultMaxChars: 1,
      maxChars: 1,
      defaultMaxBytes: 1,
      maxBytes: 1,
    ),
  };
}

const _driveTextMimeTypes = {
  'text/plain',
  'text/markdown',
  'text/csv',
  'text/html',
  'application/json',
  'application/xml',
};

const _driveBinaryMimeTypes = {
  'application/pdf',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'image/jpeg',
  'image/png',
  'image/webp',
};

const _googleWorkspaceExportMimeTypes = {
  'application/vnd.google-apps.document',
  'application/vnd.google-apps.spreadsheet',
  'application/vnd.google-apps.presentation',
};

bool _isSafeLocalIdentifier(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > 64) return false;
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpper = code >= 0x41 && code <= 0x5A;
    final isLower = code >= 0x61 && code <= 0x7A;
    final safePunctuation = code == 0x2D || code == 0x5F;
    if (!isDigit && !isUpper && !isLower && !safePunctuation) return false;
  }
  return true;
}

int _boundedInt(
  int? value, {
  required int fallback,
  required int min,
  required int max,
}) {
  final effective = value ?? fallback;
  if (effective < min) return min;
  if (effective > max) return max;
  return effective;
}

_ClippedString _clipString(String value, int maxChars) {
  final clipped = value.length > maxChars
      ? value.substring(0, maxChars)
      : value;
  return _ClippedString(
    clipped,
    clipped.length < value.length,
    _utf8ByteCount(clipped),
  );
}

int _utf8ByteCount(String value) {
  var bytes = 0;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code <= 0x7F) {
      bytes += 1;
    } else if (code <= 0x7FF) {
      bytes += 2;
    } else if (code >= 0xD800 && code <= 0xDBFF) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

class _ConnectorContentLimits {
  const _ConnectorContentLimits({
    required this.defaultMaxChars,
    required this.maxChars,
    required this.defaultMaxBytes,
    required this.maxBytes,
  });

  final int defaultMaxChars;
  final int maxChars;
  final int defaultMaxBytes;
  final int maxBytes;
}

class _ClippedString {
  const _ClippedString(this.value, this.truncated, this.byteCount);

  final String value;
  final bool truncated;
  final int byteCount;
}
