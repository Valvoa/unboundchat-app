// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:http/http.dart' as http;

import '../../../../core/database/database.dart';
import '../../domain/drive_write_eligibility.dart';
import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../repositories/connector_metadata_repository.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';

final googleDriveWriteClientProvider = Provider<DriveWriteClient>((ref) {
  return GoogleDriveWriteClient(
    clientFactory: ref.watch(googleConnectorClientFactoryProvider),
    metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
  );
});

abstract interface class DriveWriteClient {
  Future<DriveWriteValidationResult> validateUpload(DriveUploadRequest request);

  Future<DriveWriteResult> upload(
    DriveUploadRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });

  Future<DriveWriteValidationResult> validateShare(DriveShareRequest request);

  Future<DriveWriteResult> share(
    DriveShareRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });

  Future<DriveWriteValidationResult> validateMove(DriveMoveRequest request);

  Future<DriveWriteResult> move(
    DriveMoveRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });

  Future<DriveWriteValidationResult> validateDelete(DriveDeleteRequest request);

  Future<DriveWriteResult> delete(
    DriveDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });
}

class GoogleDriveWriteClient implements DriveWriteClient {
  GoogleDriveWriteClient({
    required GoogleConnectorClientFactory clientFactory,
    required ConnectorMetadataRepository metadataRepository,
    DateTime Function()? now,
  }) : _clientFactory = clientFactory,
       _metadataRepository = metadataRepository,
       _now = now ?? DateTime.now;

  static const _uploadFileFields =
      'id,name,mimeType,createdTime,modifiedTime,parents,size,version,'
      'trashed';
  static const _uploadKeyProperty = 'unboundUploadKey';

  final GoogleConnectorClientFactory _clientFactory;
  final ConnectorMetadataRepository _metadataRepository;
  final DateTime Function() _now;

  @override
  Future<DriveWriteValidationResult> validateUpload(
    DriveUploadRequest request,
  ) async {
    final account = await _loadWritableDriveAccount(request.accountId);
    if (!account.ok) return account.toValidationResult();
    if (!_isSafeDriveFileName(request.fileName)) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    final byteCount = request.bytes.isNotEmpty
        ? request.bytes.length
        : request.declaredByteCount;
    if (byteCount == null || byteCount <= 0 || byteCount > maxDriveWriteBytes) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    if (_safeMimeType(request.mimeType) == null) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    if (request.parentFolderItemUuid != null) {
      final folder = await _loadWritableDriveItem(
        accountId: request.accountId,
        itemUuid: request.parentFolderItemUuid!,
        expectedKind: ConnectorItemKind.folder,
      );
      if (!folder.ok) return folder.toValidationResult();
    }
    return DriveWriteValidationResult.ok(account: account.account);
  }

  @override
  Future<DriveWriteResult> upload(
    DriveUploadRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
    }
    final validation = await validateUpload(request);
    if (!validation.ok) return DriveWriteResult.failed(validation.errorType!);
    if (request.bytes.isEmpty) {
      return DriveWriteResult.failed(DriveWriteErrorType.invalidPayload);
    }

    GoogleConnectorAuthorizedApi<google_drive.DriveApi>? authorized;
    try {
      final account = validation.account!;
      final folder = request.parentFolderItemUuid == null
          ? null
          : (await _loadWritableDriveItem(
              accountId: request.accountId,
              itemUuid: request.parentFolderItemUuid!,
              expectedKind: ConnectorItemKind.folder,
            )).item;
      authorized = await _clientFactory.driveApi(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
      }
      final mimeType = _safeMimeType(request.mimeType)!;
      final idempotencyKey = request.idempotencyKey;
      final uploadKey = idempotencyKey == null
          ? null
          : _idempotentUploadKey(idempotencyKey);
      // A retry after an unclear result reuses the file the earlier attempt
      // already created instead of uploading the same bytes again.
      final earlier = uploadKey == null
          ? null
          : (await abortGoogleConnectorOperationOnCancellation(
              operation: authorized.api.files.list(
                q:
                    "appProperties has { key='$_uploadKeyProperty' and "
                    "value='$uploadKey' } and trashed = false",
                pageSize: 1,
                supportsAllDrives: true,
                includeItemsFromAllDrives: true,
                $fields: 'files($_uploadFileFields)',
              ),
              cancellationSignal: cancellationSignal,
              abort: authorized.close,
            )).files?.firstOrNull;
      final created =
          earlier ??
          await abortGoogleConnectorOperationOnCancellation<google_drive.File>(
            operation: authorized.api.files.create(
              google_drive.File(
                name: request.fileName,
                mimeType: mimeType,
                parents: folder?.providerItemId == null
                    ? null
                    : [folder!.providerItemId!],
                appProperties: uploadKey == null
                    ? null
                    : {_uploadKeyProperty: uploadKey},
              ),
              supportsAllDrives: true,
              uploadMedia: google_drive.Media(
                Stream.value(request.bytes),
                request.bytes.length,
                contentType: mimeType,
              ),
              $fields: _uploadFileFields,
            ),
            cancellationSignal: cancellationSignal,
            abort: authorized.close,
          );
      final providerItemId = _safeProviderId(created.id);
      if (providerItemId == null) {
        return DriveWriteResult.failed(DriveWriteErrorType.providerError);
      }
      final item = await _metadataRepository.upsertItem(
        accountId: account.id,
        provider: ConnectorProviderType.googleDrive.storageValue,
        itemType: ConnectorItemKind.file.storageValue,
        providerItemIdHash: _hashProviderValue(
          kind: ConnectorItemKind.file,
          scope: 'item',
          value: providerItemId,
        ),
        providerItemId: providerItemId,
        parentProviderItemId: _safeProviderId(
          created.parents?.isNotEmpty == true
              ? created.parents!.first
              : folder?.providerItemId,
        ),
        parentProviderItemIdHash: _hashOptionalProviderValue(
          kind: ConnectorItemKind.file,
          scope: 'parent',
          value: created.parents?.isNotEmpty == true
              ? created.parents!.first
              : folder?.providerItemId,
        ),
        title: _safeDriveFileName(created.name) ?? request.fileName,
        mimeType: _safeMimeType(created.mimeType) ?? mimeType,
        providerCreatedAt: created.createdTime?.toUtc(),
        providerUpdatedAt: created.modifiedTime?.toUtc(),
        stableHash: _hashOptionalProviderValue(
          kind: ConnectorItemKind.file,
          scope: 'stable',
          value:
              '${created.size ?? request.bytes.length}:'
              '${created.version ?? ''}:'
              '${created.modifiedTime?.toUtc().toIso8601String() ?? ''}',
        ),
        versionToken: _safeVersionToken(created.version),
        isDeleted: created.trashed == true,
        deletedAt: created.trashed == true
            ? created.modifiedTime?.toUtc()
            : null,
        metadata: withDriveWriteEligibility(
          metadata: {
            'isFolder': false,
            'parentCount': created.parents?.length ?? (folder == null ? 0 : 1),
          },
          eligibility: DriveWriteEligibility.appCreated,
          recordedAt: _now(),
        ),
      );
      return DriveWriteResult.ok({
        'status': 'executed',
        'action_type': 'drive_upload',
        'provider': ConnectorProviderType.googleDrive.storageValue,
        'account_id': account.id,
        'item_uuid': item.itemUuid,
        'item_kind': ConnectorItemKind.file.storageValue,
        'mime_type': _safeMimeType(item.mimeType) ?? mimeType,
        'byte_count': request.bytes.length,
        'write_eligibility': DriveWriteEligibility.appCreated.storageValue,
      });
    } catch (error) {
      return DriveWriteResult.failed(_errorType(error));
    } finally {
      authorized?.close();
    }
  }

  @override
  Future<DriveWriteValidationResult> validateShare(
    DriveShareRequest request,
  ) async {
    final item = await _loadWritableDriveItem(
      accountId: request.accountId,
      itemUuid: request.itemUuid,
    );
    if (!item.ok) return item.toValidationResult();
    if (_safeShareRole(request.role) == null ||
        _safeShareType(request.shareType) == null ||
        !_shareRecipientValid(request)) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    return DriveWriteValidationResult.ok(
      account: item.account,
      item: item.item,
    );
  }

  @override
  Future<DriveWriteResult> share(
    DriveShareRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
    }
    final validation = await validateShare(request);
    if (!validation.ok) return DriveWriteResult.failed(validation.errorType!);

    GoogleConnectorAuthorizedApi<google_drive.DriveApi>? authorized;
    try {
      final account = validation.account!;
      final item = validation.item!;
      authorized = await _clientFactory.driveApi(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
      }
      final shareType = _safeShareType(request.shareType)!;
      await abortGoogleConnectorOperationOnCancellation(
        operation: authorized.api.permissions.create(
          google_drive.Permission(
            type: shareType,
            role: _safeShareRole(request.role),
            emailAddress: shareType == 'user' || shareType == 'group'
                ? request.recipientEmail?.trim()
                : null,
            domain: shareType == 'domain' ? request.domain?.trim() : null,
            allowFileDiscovery: shareType == 'domain' || shareType == 'anyone'
                ? request.allowFileDiscovery == true
                : null,
          ),
          item.providerItemId!,
          sendNotificationEmail: request.sendNotificationEmail == true,
          supportsAllDrives: true,
          $fields: 'id,type,role',
        ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      return DriveWriteResult.ok({
        'status': 'executed',
        'action_type': 'drive_share',
        'provider': ConnectorProviderType.googleDrive.storageValue,
        'account_id': account.id,
        'item_uuid': item.itemUuid,
        'item_kind': item.itemType,
        'role': _safeShareRole(request.role),
        'share_type': shareType,
        'recipient_count': shareType == 'anyone' ? 0 : 1,
        'write_eligibility': driveWriteEligibilityFromMetadata(
          _decodeMetadata(item.metadata),
        ).storageValue,
      });
    } catch (error) {
      return DriveWriteResult.failed(_errorType(error));
    } finally {
      authorized?.close();
    }
  }

  @override
  Future<DriveWriteValidationResult> validateMove(
    DriveMoveRequest request,
  ) async {
    final item = await _loadWritableDriveItem(
      accountId: request.accountId,
      itemUuid: request.itemUuid,
    );
    if (!item.ok) return item.toValidationResult();
    final hasName =
        request.newName != null && request.newName!.trim().isNotEmpty;
    if (hasName && !_isSafeDriveFileName(request.newName!)) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    if (!hasName && request.destinationFolderItemUuid == null) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    if (request.destinationFolderItemUuid != null) {
      final folder = await _loadWritableDriveItem(
        accountId: request.accountId,
        itemUuid: request.destinationFolderItemUuid!,
        expectedKind: ConnectorItemKind.folder,
      );
      if (!folder.ok) return folder.toValidationResult();
      if (item.item?.parentProviderItemId == null) {
        return const DriveWriteValidationResult.failed(
          DriveWriteErrorType.parentMissing,
        );
      }
    }
    return DriveWriteValidationResult.ok(
      account: item.account,
      item: item.item,
    );
  }

  @override
  Future<DriveWriteResult> move(
    DriveMoveRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
    }
    final validation = await validateMove(request);
    if (!validation.ok) return DriveWriteResult.failed(validation.errorType!);

    GoogleConnectorAuthorizedApi<google_drive.DriveApi>? authorized;
    try {
      final account = validation.account!;
      final item = validation.item!;
      final destination = request.destinationFolderItemUuid == null
          ? null
          : (await _loadWritableDriveItem(
              accountId: request.accountId,
              itemUuid: request.destinationFolderItemUuid!,
              expectedKind: ConnectorItemKind.folder,
            )).item;
      authorized = await _clientFactory.driveApi(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
      }
      final updated = await abortGoogleConnectorOperationOnCancellation(
        operation: authorized.api.files.update(
          google_drive.File(name: _safeDriveFileName(request.newName)),
          item.providerItemId!,
          addParents: destination?.providerItemId,
          removeParents: destination == null ? null : item.parentProviderItemId,
          supportsAllDrives: true,
          $fields:
              'id,name,mimeType,createdTime,modifiedTime,parents,size,version,'
              'trashed',
        ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      final providerItemId =
          _safeProviderId(updated.id) ?? item.providerItemId!;
      final metadata = _decodeMetadata(item.metadata);
      final eligibility = driveWriteEligibilityFromMetadata(metadata);
      final kind = ConnectorItemKind.fromStorageValue(item.itemType);
      await _metadataRepository.upsertItem(
        itemUuid: item.itemUuid,
        accountId: account.id,
        provider: ConnectorProviderType.googleDrive.storageValue,
        itemType: kind.storageValue,
        providerItemIdHash: item.providerItemIdHash,
        providerItemId: providerItemId,
        parentProviderItemId: _safeProviderId(
          updated.parents?.isNotEmpty == true
              ? updated.parents!.first
              : item.parentProviderItemId,
        ),
        parentProviderItemIdHash: _hashOptionalProviderValue(
          kind: kind,
          scope: 'parent',
          value: updated.parents?.isNotEmpty == true
              ? updated.parents!.first
              : item.parentProviderItemId,
        ),
        title:
            _safeDriveFileName(updated.name) ??
            _safeDriveFileName(request.newName) ??
            item.title,
        mimeType: _safeMimeType(updated.mimeType) ?? item.mimeType,
        providerCreatedAt:
            updated.createdTime?.toUtc() ?? item.providerCreatedAt,
        providerUpdatedAt: updated.modifiedTime?.toUtc(),
        stableHash: _hashOptionalProviderValue(
          kind: kind,
          scope: 'stable',
          value:
              '${updated.size ?? ''}:${updated.version ?? ''}:'
              '${updated.modifiedTime?.toUtc().toIso8601String() ?? ''}',
        ),
        versionToken: _safeVersionToken(updated.version),
        isDeleted: updated.trashed == true,
        deletedAt: updated.trashed == true
            ? updated.modifiedTime?.toUtc()
            : null,
        metadata: withDriveWriteEligibility(
          metadata: {
            'isFolder': kind == ConnectorItemKind.folder,
            'parentCount': updated.parents?.length ?? 0,
          },
          eligibility: eligibility,
          recordedAt: _now(),
        ),
      );
      return DriveWriteResult.ok({
        'status': 'executed',
        'action_type': request.destinationFolderItemUuid == null
            ? 'drive_rename'
            : 'drive_move',
        'provider': ConnectorProviderType.googleDrive.storageValue,
        'account_id': account.id,
        'item_uuid': item.itemUuid,
        'item_kind': kind.storageValue,
        'write_eligibility': eligibility.storageValue,
      });
    } catch (error) {
      return DriveWriteResult.failed(_errorType(error));
    } finally {
      authorized?.close();
    }
  }

  @override
  Future<DriveWriteValidationResult> validateDelete(
    DriveDeleteRequest request,
  ) async {
    final item = await _loadWritableDriveItem(
      accountId: request.accountId,
      itemUuid: request.itemUuid,
    );
    if (!item.ok) return item.toValidationResult();
    if (_safeDeleteMode(request.deleteMode) == null) {
      return const DriveWriteValidationResult.failed(
        DriveWriteErrorType.invalidPayload,
      );
    }
    return DriveWriteValidationResult.ok(
      account: item.account,
      item: item.item,
    );
  }

  @override
  Future<DriveWriteResult> delete(
    DriveDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
    }
    final validation = await validateDelete(request);
    if (!validation.ok) return DriveWriteResult.failed(validation.errorType!);

    GoogleConnectorAuthorizedApi<google_drive.DriveApi>? authorized;
    try {
      final account = validation.account!;
      final item = validation.item!;
      final mode = _safeDeleteMode(request.deleteMode)!;
      authorized = await _clientFactory.driveApi(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return DriveWriteResult.failed(DriveWriteErrorType.transientNetwork);
      }
      if (mode == 'delete') {
        await abortGoogleConnectorOperationOnCancellation(
          operation: authorized.api.files.delete(
            item.providerItemId!,
            supportsAllDrives: true,
          ),
          cancellationSignal: cancellationSignal,
          abort: authorized.close,
        );
      } else {
        await abortGoogleConnectorOperationOnCancellation(
          operation: authorized.api.files.update(
            google_drive.File(trashed: true),
            item.providerItemId!,
            supportsAllDrives: true,
            $fields: 'id,trashed,modifiedTime',
          ),
          cancellationSignal: cancellationSignal,
          abort: authorized.close,
        );
      }
      await _metadataRepository.markItemDeleted(
        accountId: account.id,
        itemUuid: item.itemUuid,
        deletedAt: _now(),
      );
      return DriveWriteResult.ok({
        'status': 'executed',
        'action_type': mode == 'delete' ? 'drive_delete' : 'drive_trash',
        'provider': ConnectorProviderType.googleDrive.storageValue,
        'account_id': account.id,
        'item_uuid': item.itemUuid,
        'item_kind': item.itemType,
        'delete_mode': mode,
        'write_eligibility': driveWriteEligibilityFromMetadata(
          _decodeMetadata(item.metadata),
        ).storageValue,
      });
    } catch (error) {
      return DriveWriteResult.failed(_errorType(error));
    } finally {
      authorized?.close();
    }
  }

  Future<_AccountLoadResult> _loadWritableDriveAccount(int accountId) async {
    final account = await _metadataRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null) {
      return const _AccountLoadResult.error(DriveWriteErrorType.notConnected);
    }
    if (ConnectorProviderType.fromStorageValue(account.provider) !=
        ConnectorProviderType.googleDrive) {
      return const _AccountLoadResult.error(DriveWriteErrorType.invalidTarget);
    }
    if (account.status != ConnectorAccountStatuses.connected) {
      return const _AccountLoadResult.error(DriveWriteErrorType.notConnected);
    }
    if (!hasRequiredGoogleConnectorScopes(
      grantedScopes: _decodeScopes(account.grantedScopesJson),
      operation: GoogleConnectorOperation.driveFileWrite,
    )) {
      return const _AccountLoadResult.error(DriveWriteErrorType.scopeMissing);
    }
    return _AccountLoadResult.ok(account);
  }

  Future<_ItemLoadResult> _loadWritableDriveItem({
    required int accountId,
    required String itemUuid,
    ConnectorItemKind? expectedKind,
  }) async {
    final account = await _loadWritableDriveAccount(accountId);
    if (!account.ok) {
      return _ItemLoadResult.error(account.errorType!);
    }
    final item = await _metadataRepository.getItem(
      accountId: accountId,
      itemUuid: itemUuid,
      includeDeleted: false,
    );
    if (item == null ||
        ConnectorProviderType.fromStorageValue(item.provider) !=
            ConnectorProviderType.googleDrive) {
      return const _ItemLoadResult.error(DriveWriteErrorType.invalidTarget);
    }
    final kind = ConnectorItemKind.fromStorageValue(item.itemType);
    if (expectedKind != null && kind != expectedKind) {
      return const _ItemLoadResult.error(DriveWriteErrorType.invalidTarget);
    }
    if (_safeProviderId(item.providerItemId) == null) {
      return const _ItemLoadResult.error(
        DriveWriteErrorType.providerHandleMissing,
      );
    }
    final eligibility = driveWriteEligibilityFromMetadata(
      _decodeMetadata(item.metadata),
    );
    if (!eligibility.allowsExternalWrite) {
      return const _ItemLoadResult.error(
        DriveWriteErrorType.writeTargetNotGranted,
      );
    }
    return _ItemLoadResult.ok(account.account!, item);
  }
}

const maxDriveWriteBytes = 20 * 1024 * 1024;

class DriveUploadRequest {
  const DriveUploadRequest({
    required this.accountId,
    required this.fileName,
    required this.mimeType,
    this.bytes = const <int>[],
    this.declaredByteCount,
    this.parentFolderItemUuid,
    this.idempotencyKey,
  });

  final int accountId;
  final String fileName;
  final List<int> bytes;
  final int? declaredByteCount;
  final String? mimeType;
  final String? parentFolderItemUuid;

  /// Stable key of the approved operation. When set, a retry after an unclear
  /// result reuses the file the earlier attempt uploaded instead of creating
  /// a second one.
  final String? idempotencyKey;
}

String _idempotentUploadKey(String idempotencyKey) => sha256
    .convert(utf8.encode('unbound_drive_upload_key_v1:$idempotencyKey'))
    .toString();

class DriveShareRequest {
  const DriveShareRequest({
    required this.accountId,
    required this.itemUuid,
    required this.shareType,
    required this.role,
    this.recipientEmail,
    this.domain,
    this.allowFileDiscovery,
    this.sendNotificationEmail,
  });

  final int accountId;
  final String itemUuid;
  final String shareType;
  final String role;
  final String? recipientEmail;
  final String? domain;
  final bool? allowFileDiscovery;
  final bool? sendNotificationEmail;
}

class DriveMoveRequest {
  const DriveMoveRequest({
    required this.accountId,
    required this.itemUuid,
    this.destinationFolderItemUuid,
    this.newName,
  });

  final int accountId;
  final String itemUuid;
  final String? destinationFolderItemUuid;
  final String? newName;
}

class DriveDeleteRequest {
  const DriveDeleteRequest({
    required this.accountId,
    required this.itemUuid,
    required this.deleteMode,
  });

  final int accountId;
  final String itemUuid;
  final String deleteMode;
}

enum DriveWriteErrorType {
  notConnected,
  scopeMissing,
  invalidTarget,
  invalidPayload,
  writeTargetNotGranted,
  providerHandleMissing,
  parentMissing,
  transientNetwork,
  providerError;

  String get storageValue {
    return switch (this) {
      DriveWriteErrorType.notConnected => 'not_connected',
      DriveWriteErrorType.scopeMissing => 'scope_missing',
      DriveWriteErrorType.invalidTarget => 'invalid_target',
      DriveWriteErrorType.invalidPayload => 'invalid_payload',
      DriveWriteErrorType.writeTargetNotGranted => 'write_target_not_granted',
      DriveWriteErrorType.providerHandleMissing => 'provider_handle_missing',
      DriveWriteErrorType.parentMissing => 'parent_missing',
      DriveWriteErrorType.transientNetwork => 'transient_network',
      DriveWriteErrorType.providerError => 'provider_error',
    };
  }
}

class DriveWriteValidationResult {
  const DriveWriteValidationResult._({
    required this.ok,
    this.errorType,
    this.account,
    this.item,
  });

  const DriveWriteValidationResult.ok({
    ConnectorAccount? account,
    ConnectorItem? item,
  }) : this._(ok: true, account: account, item: item);

  const DriveWriteValidationResult.failed(DriveWriteErrorType errorType)
    : this._(ok: false, errorType: errorType);

  final bool ok;
  final DriveWriteErrorType? errorType;
  final ConnectorAccount? account;
  final ConnectorItem? item;
}

class DriveWriteResult {
  const DriveWriteResult({required this.data, this.errorType});

  factory DriveWriteResult.ok(Map<String, dynamic> data) {
    return DriveWriteResult(data: data);
  }

  factory DriveWriteResult.failed(DriveWriteErrorType errorType) {
    return DriveWriteResult(
      data: {'status': 'failed', 'error_type': errorType.storageValue},
      errorType: errorType,
    );
  }

  final Map<String, dynamic> data;
  final DriveWriteErrorType? errorType;

  bool get ok => errorType == null;
}

class _AccountLoadResult {
  const _AccountLoadResult.ok(this.account) : errorType = null;

  const _AccountLoadResult.error(this.errorType) : account = null;

  final ConnectorAccount? account;
  final DriveWriteErrorType? errorType;

  bool get ok => account != null;

  DriveWriteValidationResult toValidationResult() {
    return ok
        ? DriveWriteValidationResult.ok(account: account)
        : DriveWriteValidationResult.failed(errorType!);
  }
}

class _ItemLoadResult {
  const _ItemLoadResult.ok(this.account, this.item) : errorType = null;

  const _ItemLoadResult.error(this.errorType) : account = null, item = null;

  final ConnectorAccount? account;
  final ConnectorItem? item;
  final DriveWriteErrorType? errorType;

  bool get ok => account != null && item != null;

  DriveWriteValidationResult toValidationResult() {
    return ok
        ? DriveWriteValidationResult.ok(account: account, item: item)
        : DriveWriteValidationResult.failed(errorType!);
  }
}

DriveWriteErrorType _errorType(Object error) {
  if (error is GoogleConnectorAuthException) {
    return switch (error.type) {
      GoogleConnectorAuthErrorType.notConnected =>
        DriveWriteErrorType.notConnected,
      GoogleConnectorAuthErrorType.scopeMissing =>
        DriveWriteErrorType.scopeMissing,
      GoogleConnectorAuthErrorType.transientNetwork =>
        DriveWriteErrorType.transientNetwork,
      GoogleConnectorAuthErrorType.authUnavailable ||
      GoogleConnectorAuthErrorType.providerError ||
      GoogleConnectorAuthErrorType.userCancelled =>
        DriveWriteErrorType.providerError,
    };
  }
  if (error is TimeoutException || error is http.ClientException) {
    return DriveWriteErrorType.transientNetwork;
  }
  if (error is google_drive.DetailedApiRequestError ||
      error is google_drive.ApiRequestError) {
    return DriveWriteErrorType.providerError;
  }
  return DriveWriteErrorType.providerError;
}

List<String> _decodeScopes(String encoded) => decodeConnectorScopes(encoded);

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

String? _safeProviderId(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 512) return null;
  if (trimmed.contains('?') ||
      trimmed.contains('&') ||
      trimmed.contains('://')) {
    return null;
  }
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(trimmed)) return null;
  return trimmed;
}

String? _safeDriveFileName(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 160) return null;
  if (trimmed == '.' || trimmed == '..') return null;
  if (trimmed.contains('/') || trimmed.contains(r'\')) return null;
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(trimmed)) return null;
  return trimmed;
}

bool _isSafeDriveFileName(String value) => _safeDriveFileName(value) != null;

String? _safeMimeType(String? value) {
  final trimmed = value?.trim().toLowerCase();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 127) return null;
  if (!RegExp(r'^[a-z0-9.+_-]+/[a-z0-9.+_-]+$').hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

String? _safeVersionToken(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 512) return null;
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(trimmed)) return null;
  return trimmed;
}

String? _safeShareRole(String value) {
  return switch (value.trim().toLowerCase()) {
    'reader' => 'reader',
    'commenter' => 'commenter',
    'writer' => 'writer',
    _ => null,
  };
}

String? _safeShareType(String value) {
  return switch (value.trim().toLowerCase()) {
    'user' => 'user',
    'group' => 'group',
    'domain' => 'domain',
    'anyone' => 'anyone',
    _ => null,
  };
}

bool _shareRecipientValid(DriveShareRequest request) {
  final type = _safeShareType(request.shareType);
  if (type == 'user' || type == 'group') {
    return _safeEmail(request.recipientEmail) != null;
  }
  if (type == 'domain') return _safeDomain(request.domain) != null;
  return type == 'anyone' &&
      request.recipientEmail == null &&
      request.domain == null;
}

String? _safeEmail(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 254) return null;
  if (RegExp(r'[\x00-\x1F\x7F\s]').hasMatch(trimmed)) return null;
  if (!RegExp(
    r'^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$',
    caseSensitive: false,
  ).hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

String? _safeDomain(String? value) {
  final trimmed = value?.trim().toLowerCase();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 253) return null;
  if (!RegExp(r'^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$').hasMatch(trimmed)) {
    return null;
  }
  if (trimmed.contains('..')) return null;
  return trimmed;
}

String? _safeDeleteMode(String value) {
  return switch (value.trim().toLowerCase()) {
    'trash' => 'trash',
    'delete' => 'delete',
    _ => null,
  };
}

String _hashProviderValue({
  required ConnectorItemKind kind,
  required String scope,
  required String value,
}) {
  return sha256
      .convert(
        utf8.encode(
          'connector_metadata_v1:${ConnectorProviderType.googleDrive.storageValue}:'
          '${kind.storageValue}:$scope:$value',
        ),
      )
      .toString();
}

String? _hashOptionalProviderValue({
  required ConnectorItemKind kind,
  required String scope,
  required String? value,
}) {
  final safe = _safeProviderId(value);
  if (safe == null) return null;
  return _hashProviderValue(kind: kind, scope: scope, value: safe);
}
