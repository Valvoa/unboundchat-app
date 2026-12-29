// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;

import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../sync/connector_metadata_sync_models.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';
import 'google_connector_error_mapper.dart';
import 'google_connector_gmail_metadata_mapper.dart';

final googleGmailMetadataSyncClientProvider =
    Provider<GoogleGmailMetadataSyncClient>((ref) {
      return GoogleGmailMetadataSyncClient(
        ref.watch(googleConnectorClientFactoryProvider),
      );
    });

final googleDriveMetadataSyncClientProvider =
    Provider<GoogleDriveMetadataSyncClient>((ref) {
      return GoogleDriveMetadataSyncClient(
        ref.watch(googleConnectorClientFactoryProvider),
      );
    });

class GoogleGmailMetadataSyncClient implements ConnectorMetadataProviderClient {
  GoogleGmailMetadataSyncClient(this._clientFactory);

  static const _userId = 'me';
  static const _inboxLabelIds = ['INBOX'];
  static const _messageListFields =
      'messages(id,threadId),nextPageToken,resultSizeEstimate';
  static const _threadListFields =
      'threads(id),nextPageToken,resultSizeEstimate';
  static const _messageFields =
      'id,threadId,historyId,internalDate,labelIds,snippet,sizeEstimate,'
      'payload/headers';
  static const _threadFields =
      'id,historyId,snippet,messages(id,threadId,historyId,internalDate,'
      'labelIds,snippet,sizeEstimate,payload/headers)';

  final GoogleConnectorClientFactory _clientFactory;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.gmail;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.message,
    ConnectorItemKind.thread,
  };

  @override
  Future<ConnectorMetadataPageResult> fetchMetadataPage(
    ConnectorMetadataPageRequest request,
  ) async {
    GoogleConnectorAuthorizedApi<google_gmail.GmailApi>? authorized;
    try {
      authorized = await _clientFactory.gmailApi(
        operations: const [GoogleConnectorOperation.gmailMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: request.account.providerAccountIdHash,
        knownGrantedScopes: request.account.grantedScopes,
      );

      return await switch (request.itemKind) {
        ConnectorItemKind.message => _fetchMessageMetadataPage(
          authorized.api,
          request,
        ),
        ConnectorItemKind.thread => _fetchThreadMetadataPage(
          authorized.api,
          request,
        ),
        _ => const ConnectorMetadataPageResult(items: []),
      };
    } on ConnectorMetadataSyncCancelled {
      rethrow;
    } catch (error) {
      throw _syncExceptionFor(error);
    } finally {
      authorized?.close();
    }
  }

  Future<ConnectorMetadataPageResult> _fetchMessageMetadataPage(
    google_gmail.GmailApi api,
    ConnectorMetadataPageRequest request,
  ) async {
    final response = await api.users.messages.list(
      _userId,
      maxResults: request.pageSize,
      pageToken: request.cursorToken,
      labelIds: _inboxLabelIds,
      includeSpamTrash: false,
      q: null,
      $fields: _messageListFields,
    );

    final items = <ConnectorMetadataSyncItem>[];
    for (final listed in response.messages ?? const <google_gmail.Message>[]) {
      request.cancellationToken.throwIfCancelled();
      final messageId = listed.id;
      if (messageId == null || messageId.isEmpty) continue;
      final message = await api.users.messages.get(
        _userId,
        messageId,
        format: 'metadata',
        metadataHeaders: googleGmailMetadataHeaders,
        $fields: _messageFields,
      );
      final item = googleGmailMessageSyncItem(
        message,
        fallbackMessageId: messageId,
      );
      if (item != null) items.add(item);
    }

    return ConnectorMetadataPageResult(
      items: List.unmodifiable(items),
      nextCursorToken: response.nextPageToken,
    );
  }

  Future<ConnectorMetadataPageResult> _fetchThreadMetadataPage(
    google_gmail.GmailApi api,
    ConnectorMetadataPageRequest request,
  ) async {
    final response = await api.users.threads.list(
      _userId,
      maxResults: request.pageSize,
      pageToken: request.cursorToken,
      labelIds: _inboxLabelIds,
      includeSpamTrash: false,
      q: null,
      $fields: _threadListFields,
    );

    final items = <ConnectorMetadataSyncItem>[];
    for (final listed in response.threads ?? const <google_gmail.Thread>[]) {
      request.cancellationToken.throwIfCancelled();
      final threadId = listed.id;
      if (threadId == null || threadId.isEmpty) continue;
      final thread = await api.users.threads.get(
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

    return ConnectorMetadataPageResult(
      items: List.unmodifiable(items),
      nextCursorToken: response.nextPageToken,
    );
  }
}

class GoogleDriveMetadataSyncClient implements ConnectorMetadataProviderClient {
  GoogleDriveMetadataSyncClient(this._clientFactory);

  static const _folderMimeType = 'application/vnd.google-apps.folder';
  static const _fields =
      'nextPageToken,files(id,name,mimeType,createdTime,modifiedTime,'
      'description,md5Checksum,version,parents,trashed)';

  final GoogleConnectorClientFactory _clientFactory;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.googleDrive;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.file,
    ConnectorItemKind.folder,
  };

  @override
  Future<ConnectorMetadataPageResult> fetchMetadataPage(
    ConnectorMetadataPageRequest request,
  ) async {
    GoogleConnectorAuthorizedApi<google_drive.DriveApi>? authorized;
    try {
      authorized = await _clientFactory.driveApi(
        operations: const [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: request.account.providerAccountIdHash,
        knownGrantedScopes: request.account.grantedScopes,
      );

      final response = await authorized.api.files.list(
        pageSize: request.pageSize,
        pageToken: request.cursorToken,
        q: _queryForKind(request.itemKind),
        spaces: 'drive',
        orderBy: 'modifiedTime desc',
        includeItemsFromAllDrives: true,
        supportsAllDrives: true,
        $fields: _fields,
      );

      final items = <ConnectorMetadataSyncItem>[];
      for (final file in response.files ?? const <google_drive.File>[]) {
        request.cancellationToken.throwIfCancelled();
        if (file.trashed == true) continue;
        final id = file.id;
        if (id == null || id.isEmpty) continue;
        final kind = file.mimeType == _folderMimeType
            ? ConnectorItemKind.folder
            : ConnectorItemKind.file;
        if (kind != request.itemKind) continue;
        items.add(
          ConnectorMetadataSyncItem(
            kind: kind,
            providerItemId: id,
            parentProviderItemId: file.parents == null || file.parents!.isEmpty
                ? null
                : file.parents!.first,
            title: file.name,
            mimeType: file.mimeType,
            providerCreatedAt: file.createdTime?.toUtc(),
            providerUpdatedAt: file.modifiedTime?.toUtc(),
            snippet: file.description,
            stableHashSource:
                '${file.md5Checksum ?? ''}:${file.version ?? ''}:'
                '${file.modifiedTime?.toUtc().toIso8601String() ?? ''}',
            versionToken: file.version,
            isDeleted: file.trashed == true,
            deletedAt: file.trashed == true ? file.modifiedTime?.toUtc() : null,
            metadata: {
              'isFolder': kind == ConnectorItemKind.folder,
              'parentCount': file.parents?.length ?? 0,
              'trashed': file.trashed == true,
              if (file.description != null &&
                  file.description!.trim().isNotEmpty)
                ConnectorSnippetMetadataKeys.source:
                    ConnectorSnippetSources.driveDescription,
            },
          ),
        );
      }

      return ConnectorMetadataPageResult(
        items: List.unmodifiable(items),
        nextCursorToken: response.nextPageToken,
      );
    } on ConnectorMetadataSyncCancelled {
      rethrow;
    } catch (error) {
      throw _syncExceptionFor(error);
    } finally {
      authorized?.close();
    }
  }

  String _queryForKind(ConnectorItemKind kind) {
    return switch (kind) {
      ConnectorItemKind.folder =>
        "mimeType = '$_folderMimeType' and trashed = false",
      ConnectorItemKind.file =>
        "mimeType != '$_folderMimeType' and trashed = false",
      _ => 'trashed = false',
    };
  }
}

ConnectorMetadataSyncException _syncExceptionFor(Object error) {
  return mapGoogleApiError(error);
}
